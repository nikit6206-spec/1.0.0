#include "Game.h"

#include <algorithm>
#include <cstring>

#include "Offsets.h"

namespace {

struct WorldService { const char *className; size_t offset; };
const WorldService kWorldServices[] = {
#include "WorldServices.inc"
};

constexpr uintptr_t kMinPointer = 0x100000000ULL;      // arm64 iOS heap and image
constexpr uintptr_t kMaxPointer = 0x0000800000000000ULL;

// Class name -> world field offsets.
const std::unordered_multimap<std::string, size_t> &WorldServiceTable() {
    static const std::unordered_multimap<std::string, size_t> table = [] {
        std::unordered_multimap<std::string, size_t> t;
        for (const WorldService &s : kWorldServices) t.emplace(s.className, s.offset);
        return t;
    }();
    return table;
}

bool Plausible(uintptr_t p) { return p >= kMinPointer && p < kMaxPointer && (p & 7) == 0; }

} // namespace

const char *StageText(Stage stage) {
    switch (stage) {
        case Stage::BuildMismatch: return "build mismatch or game still loading";
        case Stage::NoWorld:       return "no world (not in a match)";
        case Stage::NoCamera:      return "no main camera";
        case Stage::BadCamera:     return "camera matrices rejected";
        case Stage::NoRegistry:    return "player registry unreadable";
        case Stage::Ok:            return "ok";
    }
    return "?";
}

Game::Game(const MemoryReader &memory, UnityApi &unity, uintptr_t unityBase)
    : memory_(memory), unity_(unity), base_(unityBase) {}

template <typename T> T Game::value(uintptr_t address) const {
    T v{};
    if (!memory_.read(address, &v, sizeof(T))) return T{};
    return v;
}

uintptr_t Game::pointer(uintptr_t address) const {
    const uintptr_t p = value<uintptr_t>(address);
    return Plausible(p) ? p : 0;
}

// Il2CppClass::name of an object's class. Classes never move or unload, so the
// string is read once per class.
const std::string &Game::classNameOf(uintptr_t object) {
    static const std::string empty;
    if (!Plausible(object)) return empty;
    const uintptr_t klass = pointer(object);
    if (!klass) return empty;
    auto found = klassNames_.find(klass);
    if (found != klassNames_.end()) return found->second;

    const uintptr_t text = value<uintptr_t>(klass + cfg::kClassName);
    std::string name;
    for (size_t i = 0; text && i < 64; ++i) {
        const char c = value<char>(text + i);
        if (c == 0) break;
        if (c < 0x20 || c > 0x7E) return empty;
        name.push_back(c);
    }
    if (name.empty()) return empty;
    return klassNames_.emplace(klass, std::move(name)).first->second;
}

bool Game::isA(uintptr_t object, const char *name) { return classNameOf(object) == name; }

uintptr_t Game::child(uintptr_t object, size_t offset, const char *className) {
    if (!object) return 0;
    const uintptr_t p = pointer(object + offset);
    return p && isA(p, className) ? p : 0;
}

void Game::pointerArray(uintptr_t data, int count, std::vector<uintptr_t> &out) const {
    out.clear();
    if (count <= 0) return;
    out.resize(static_cast<size_t>(count));
    if (!memory_.read(data, out.data(), out.size() * sizeof(uintptr_t))) {
        out.clear();
        return;
    }
    out.erase(std::remove_if(out.begin(), out.end(), [](uintptr_t p) { return !Plausible(p); }), out.end());
}

// Elements of a T[] or a List<T> of references.
void Game::elements(uintptr_t container, int maxCount, std::vector<uintptr_t> &out) {
    out.clear();
    if (!container) return;
    const std::string &name = classNameOf(container);
    if (name.size() > 2 && name.compare(name.size() - 2, 2, "[]") == 0) {
        const int length = value<int>(container + cfg::kArrayLength);
        if (length > 0 && length <= maxCount) pointerArray(container + cfg::kArrayData, length, out);
    } else if (name == "List`1") {
        const uintptr_t items = pointer(container + cfg::kListItems);
        const int size = value<int>(container + cfg::kListSize);
        if (items && size > 0 && size <= maxCount && size <= value<int>(items + cfg::kArrayLength))
            pointerArray(items + cfg::kArrayData, size, out);
    }
}

// The TypeInfo slot holds a metadata token until the game first touches the
// class; pointer() rejects that. A name match also proves the RVA table belongs
// to this binary, which is what makes the Unity calls safe to make.
bool Game::playerLoopKlass(uintptr_t &klass, std::string *diagnostic) {
    auto fail = [&](const std::string &reason) {
        if (diagnostic) *diagnostic = reason;
        return false;
    };

    klass = pointer(base_ + cfg::kPlayerLoopHelperTypeInfo);
    if (!klass) {
        return fail("PlayerLoopHelper TypeInfo pointer is null or unreadable; check kPlayerLoopHelperTypeInfo RVA");
    }
    char name[17] = {0}, ns[17] = {0};
    const uintptr_t nameAt = value<uintptr_t>(klass + cfg::kClassName);
    const uintptr_t nsAt = value<uintptr_t>(klass + cfg::kClassNamespace);
    if (!nameAt || !nsAt) {
        return fail("PlayerLoopHelper class name/namespace pointer is null; IL2CPP layout or RVA may be stale");
    }
    if (!memory_.read(nameAt, name, sizeof(name)) || !memory_.read(nsAt, ns, sizeof(ns))) {
        return fail("PlayerLoopHelper class name/namespace memory read failed");
    }
    if (std::memcmp(name, "PlayerLoopHelper", 17) != 0 ||
        std::memcmp(ns, "VContainer.Unity", 17) != 0) {
        return fail(std::string("PlayerLoopHelper identity mismatch: class='") + name +
                    "' namespace='" + ns + "' (expected VContainer.Unity.PlayerLoopHelper)");
    }
    if (diagnostic) *diagnostic = "PlayerLoopHelper identity verified";
    return true;
}

void Game::findWorld() {
    uintptr_t helper = 0;
    std::string helperDiagnostic;
    if (!playerLoopKlass(helper, &helperDiagnostic)) {
        world_ = 0;
        worldDiagnostic_ = "world scan aborted: " + helperDiagnostic;
        return;
    }
    const uintptr_t statics = pointer(helper + cfg::kClassStatics);
    if (!statics) {
        world_ = 0;
        worldDiagnostic_ = "PlayerLoopHelper statics pointer is null/unreadable; check kClassStatics layout";
        return;
    }

    uintptr_t match = 0, host = 0;
    std::vector<uintptr_t> runners, items, services;
    elements(pointer(statics), 32, runners);
    size_t itemsVisited = 0;
    size_t servicesVisited = 0;
    size_t namedServices = 0;
    for (uintptr_t runner : runners) {
        const uintptr_t queue = pointer(runner + cfg::kRunnerQueue);
        if (!queue) continue;
        elements(pointer(queue + cfg::kFreeListValues), 8192, items);
        itemsVisited += items.size();
        for (uintptr_t item : items) {
            if (value<uint8_t>(item + cfg::kLoopItemDisposed) == 1) continue;
            elements(pointer(item + cfg::kLoopItemEntries), 4096, services);
            servicesVisited += services.size();
            for (uintptr_t service : services) {
                const std::string &name = classNameOf(service);
                if (name.empty()) continue;
                ++namedServices;
                const auto range = WorldServiceTable().equal_range(name);
                for (auto it = range.first; it != range.second; ++it) {
                    const uintptr_t candidate = pointer(service + it->second);
                    if (!candidate) continue;
                    if (isA(candidate, cfg::kMatchWorld)) match = candidate;
                    else if (isA(candidate, cfg::kHostWorld)) host = candidate;
                }
            }
        }
    }
    // A leftover lobby world can coexist with the match world: the match wins.
    const uintptr_t found = match ? match : host;
    if (found != world_) {
        names_.clear();
        namesReadMs_ = 0;
    }
    world_ = found;
    hostWorld_ = !match && host;
    worldDiagnostic_ = std::string("PlayerLoopHelper verified; runners=") + std::to_string(runners.size()) +
        " items=" + std::to_string(itemsVisited) +
        " services=" + std::to_string(servicesVisited) +
        " namedServices=" + std::to_string(namedServices) +
        " matchWorld=" + (match ? "yes" : "no") +
        " hostWorld=" + (host ? "yes" : "no");
}

bool Game::position(uintptr_t transform, Vec3 &out) {
    if (!isA(transform, "Transform")) return false;
    // Zero once Unity has destroyed the object.
    const uintptr_t native = value<uintptr_t>(transform + cfg::kCachedPtr);
    if (!Plausible(native)) return false;
    return unity_.transformPosition(native, out) && IsWorldPosition(out);
}

void Game::readBones(uintptr_t view, Player &player) {
    const uintptr_t bindings = child(view, cfg::kViewBindings, "CharacterBindings");
    const uintptr_t bones = child(bindings, cfg::kBindingsBones, "BonesDictionary");
    if (!bones) return;
    const uintptr_t dict = pointer(bones + cfg::kSerializedDict);
    if (!dict) return;
    const uintptr_t entries = pointer(dict + cfg::kDictEntries);
    const int count = value<int>(dict + cfg::kDictCount);
    if (!entries || count <= 0 || count > 128) return;
    if (count > value<int>(entries + cfg::kArrayLength)) return;

    for (int i = 0; i < count; ++i) {
        const uintptr_t entry = entries + cfg::kArrayData + i * cfg::kDictEntryStride;
        if (value<int>(entry) < 0) continue; // free slot
        const int key = value<int>(entry + 8);
        if (key < 0 || key >= kBoneCount) continue;
        Vec3 p;
        if (!position(pointer(entry + 16), p)) continue;
        if (Distance(p, player.root) > 4.f) continue; // detached or stale
        player.bones[key] = p;
        player.boneMask |= 1u << key;
    }
}

void Game::readPlayer(uintptr_t object, Player &player, const ReadOptions &options) {
    player.address = object;
    player.ownerId = value<uint8_t>(object + cfg::kPlayerOwnerId);
    player.team = value<uint8_t>(object + cfg::kPlayerTeam);

    if (const uintptr_t stats = child(object, cfg::kPlayerStats, cfg::kStats)) {
        uint16_t hp = 0;
        if (memory_.read(stats + cfg::kStatsHealth, &hp, sizeof(hp)) && hp <= 100) player.health = hp;
    }

    uintptr_t bodyRoot = child(object, cfg::kPlayerBodyRoot, cfg::kBodyRoot);
    uintptr_t view = 0, weaponry = 0;
    if (const uintptr_t parts = pointer(object + cfg::kPlayerParts)) {
        std::vector<uintptr_t> list;
        elements(pointer(parts + cfg::kPartsList), 256, list);
        for (uintptr_t part : list) {
            const std::string &name = classNameOf(part);
            if (name == cfg::kBoneView) view = part;
            else if (name == cfg::kWeaponry) weaponry = part;
            else if (!bodyRoot && name == cfg::kBodyRoot) bodyRoot = part;
        }
    }

    if (bodyRoot) position(pointer(bodyRoot + cfg::kBodyTransform), player.root);

    if (options.weapons && weaponry) {
        const uintptr_t weapon = child(weaponry, cfg::kWeaponContext + cfg::kActiveWeapon, cfg::kWeapon);
        if (weapon) player.weaponId = value<uint8_t>(weapon + cfg::kWeaponIdRaw);
    }
    if (options.bones && view && IsWorldPosition(player.root)) readBones(view, player);
}

// Nicknames come from the newest network snapshot. They rarely change, so the
// pass runs twice a second and only adds or replaces entries.
void Game::readNames(uint64_t nowMs) {
    if (namesReadMs_ && nowMs - namesReadMs_ < 500) return;
    namesReadMs_ = nowMs;

    const uintptr_t holder = pointer(world_ + (hostWorld_ ? cfg::kHostSnapshots : cfg::kMatchSnapshots));
    const uintptr_t buffer = holder ? pointer(holder + cfg::kSnapshotBuffer) : 0;
    const uintptr_t array = buffer ? pointer(buffer + cfg::kBufferArray) : 0;
    if (!array) return;

    std::vector<uintptr_t> snapshots;
    const int length = value<int>(array + cfg::kArrayLength);
    if (length <= 0 || length > 1024) return;
    pointerArray(array + cfg::kArrayData, length, snapshots);

    uintptr_t newest = 0;
    uint32_t tick = 0;
    for (uintptr_t s : snapshots) {
        const uint32_t t = value<uint32_t>(s + cfg::kSnapshotTick);
        if (!newest || t > tick) { newest = s; tick = t; }
    }
    if (!newest) return;

    const uintptr_t actors = pointer(newest + cfg::kSnapshotActors);
    if (!actors) return;
    const uintptr_t data = pointer(actors + cfg::kIulArray);
    const int count = value<int>(actors + cfg::kIulCount);
    if (!data || count <= 0 || count > 128 || count > value<int>(data + cfg::kArrayLength)) return;

    std::vector<uintptr_t> list, props;
    pointerArray(data + cfg::kArrayData, count, list);
    for (uintptr_t actor : list) {
        if (!isA(actor, cfg::kActor)) continue;
        const uint8_t id = value<uint8_t>(actor + cfg::kActorId);
        if (!id) continue;
        elements(pointer(actor + cfg::kActorPropsList), 32, props);
        for (uintptr_t prop : props) {
            if (!isA(prop, cfg::kActorProps)) continue;
            const uintptr_t text = pointer(prop + cfg::kPropsNickname);
            const int n = text ? value<int>(text + cfg::kStringLength) : 0;
            if (n <= 0 || n > 64) continue;
            std::u16string nick(static_cast<size_t>(n), u'\0');
            if (!memory_.read(text + cfg::kStringChars, &nick[0], nick.size() * 2)) continue;
            if (std::any_of(nick.begin(), nick.end(), [](char16_t c) { return c < 0x20; })) continue;
            names_[id] = std::move(nick);
        }
    }
}

Frame Game::read(uint64_t nowMs, const ReadOptions &options) {
    Frame frame;

    uintptr_t helper = 0;
    std::string helperDiagnostic;
    if (!playerLoopKlass(helper, &helperDiagnostic)) {
        world_ = 0;
        frame.stage = Stage::BuildMismatch;
        frame.diagnostic = helperDiagnostic;
        return frame;
    }

    // The walk is the expensive part. Repeat it once a second (lobby <-> match
    // transitions) and as soon as the cached object stops being a world.
    const bool stillWorld = world_ && isA(world_, hostWorld_ ? cfg::kHostWorld : cfg::kMatchWorld);
    if (!worldCheckedMs_ || nowMs - worldCheckedMs_ >= 1000 || (world_ && !stillWorld)) {
        worldCheckedMs_ = nowMs;
        findWorld();
    }
    if (!world_) {
        frame.stage = Stage::NoWorld;
        frame.diagnostic = worldDiagnostic_;
        return frame;
    }

    const uintptr_t camera = unity_.mainCamera();
    const uintptr_t native = camera ? value<uintptr_t>(camera + cfg::kCachedPtr) : 0;
    if (!Plausible(native)) {
        frame.stage = Stage::NoCamera;
        frame.diagnostic = camera ? "Camera.main exists but m_CachedPtr is null/invalid" :
                                    "Camera.main returned null; scene may not have an active main camera";
        return frame;
    }
    Mat4 view, projection;
    if (!unity_.cameraMatrices(native, view, projection)) {
        frame.stage = Stage::BadCamera;
        frame.diagnostic = "Unity camera matrix getter call failed";
        return frame;
    }
    if (!IsFiniteMatrix(view) || !IsFiniteMatrix(projection)) {
        frame.stage = Stage::BadCamera;
        frame.diagnostic = "camera matrix contains NaN/Inf values";
        return frame;
    }
    if (projection.m[0] == 0 || projection.m[5] == 0) {
        frame.stage = Stage::BadCamera;
        frame.diagnostic = "projection matrix has zero horizontal/vertical scale";
        return frame;
    }
    frame.viewProjection = Multiply(projection, view);
    const Vec3 eye = CameraPosition(view);

    const uintptr_t objects = pointer(world_ + (hostWorld_ ? cfg::kHostWorldObjects : cfg::kMatchWorldObjects));
    const uintptr_t registry = objects ? pointer(objects + cfg::kObjectsRegistry) : 0;
    const uintptr_t list = registry ? pointer(registry + cfg::kRegistryList) : 0;
    const uintptr_t data = list ? pointer(list + cfg::kFqfArray) : 0;
    const int count = data ? value<int>(list + cfg::kFqfCount) : -1;
    const int arrayLength = data ? value<int>(data + cfg::kArrayLength) : -1;
    frame.registryCount = count;
    if (count < 0 || count > 4096 || arrayLength < count) {
        frame.stage = Stage::NoRegistry;
        frame.diagnostic = std::string("player registry chain invalid: objects=") + (objects ? "yes" : "no") +
            " registry=" + (registry ? "yes" : "no") +
            " list=" + (list ? "yes" : "no") +
            " data=" + (data ? "yes" : "no") +
            " count=" + std::to_string(count) +
            " arrayLength=" + std::to_string(arrayLength);
        return frame;
    }

    if (!hostWorld_) {
        const uintptr_t transport = child(world_, cfg::kMatchTransport, cfg::kTransport);
        const uintptr_t actor = child(transport, cfg::kTransportActor, cfg::kActor);
        if (actor) frame.localOwner = value<uint8_t>(actor + cfg::kActorId);
    }
    if (options.names) readNames(nowMs);

    std::vector<uintptr_t> objectsList;
    pointerArray(data + cfg::kArrayData, count, objectsList);
    frame.readableObjectCount = static_cast<uint32_t>(objectsList.size());
    if (count > 0 && objectsList.empty()) {
        frame.stage = Stage::NoRegistry;
        frame.diagnostic = "player registry array exists but reading its pointer entries failed";
        return frame;
    }
    for (uintptr_t object : objectsList) {
        if (frame.players.size() >= 64) break;
        if (!isA(object, cfg::kPlayer)) continue;
        ++frame.playerClassCount;
        Player player;
        readPlayer(object, player, options);
        if (!IsWorldPosition(player.root)) continue;
        ++frame.validPlayerCount;
        player.isLocal = frame.localOwner && player.ownerId == frame.localOwner;
        if (player.isLocal) frame.localTeam = player.team;
        player.distance = Distance(eye, player.root);
        if (options.names) {
            auto found = names_.find(player.ownerId);
            if (found != names_.end()) player.name = found->second;
        }
        frame.players.push_back(std::move(player));
    }
    frame.stage = Stage::Ok;
    frame.diagnostic = std::string("world=") + (hostWorld_ ? "host" : "match") +
        " registryCount=" + std::to_string(frame.registryCount) +
        " readableObjects=" + std::to_string(frame.readableObjectCount) +
        " playerClassMatches=" + std::to_string(frame.playerClassCount) +
        " validPositions=" + std::to_string(frame.validPlayerCount) +
        " framePlayers=" + std::to_string(frame.players.size()) +
        " localOwner=" + std::to_string(frame.localOwner) +
        " localTeam=" + std::to_string(frame.localTeam);
    return frame;
}
