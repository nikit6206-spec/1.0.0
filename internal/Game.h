#pragma once
// Game state reader. Plain C++ with no iOS dependency: memory and the few Unity
// calls come through the two interfaces below, so the whole chain walk runs
// against a fake memory image in tests/.
#include <cstddef>
#include <cstdint>
#include <string>
#include <unordered_map>
#include <vector>

#include "Math.h"

struct MemoryReader {
    virtual ~MemoryReader() = default;
    // All or nothing: a partial read is a failure.
    virtual bool read(uintptr_t address, void *out, size_t size) const = 0;
};

struct UnityApi {
    virtual ~UnityApi() = default;
    // Managed Camera.main, 0 if there is none.
    virtual uintptr_t mainCamera() = 0;
    // `native` arguments are live m_CachedPtr values.
    virtual bool cameraMatrices(uintptr_t native, Mat4 &view, Mat4 &projection) = 0;
    virtual bool transformPosition(uintptr_t native, Vec3 &out) = 0;
};

// UnityEngine.HumanBodyBones values that get drawn.
enum Bone {
    kHips = 0, kLeftUpperLeg, kRightUpperLeg, kLeftLowerLeg, kRightLowerLeg,
    kLeftFoot, kRightFoot, kSpine, kChest, kNeck, kHead, kLeftShoulder,
    kRightShoulder, kLeftUpperArm, kRightUpperArm, kLeftLowerArm,
    kRightLowerArm, kLeftHand, kRightHand,
    kBoneCount
};

struct Player {
    uintptr_t address = 0;
    uint8_t ownerId = 0;
    uint8_t team = 0;
    int health = -1;          // -1 = could not be read or implausible
    uint8_t weaponId = 0;     // 0 = none or unreadable
    bool isLocal = false;
    Vec3 root;                // feet
    float distance = 0;       // metres from the camera
    uint32_t boneMask = 0;    // bit n = bones[n] is valid
    Vec3 bones[kBoneCount];
    std::u16string name;
};

struct ReadOptions {
    bool bones = true;
    bool names = true;
    bool weapons = true;
};

enum class Stage {
    BuildMismatch,   // the player-loop class is not where this dump says
    NoWorld,
    NoCamera,
    BadCamera,
    NoRegistry,
    Ok
};
const char *StageText(Stage stage);

struct Frame {
    Stage stage = Stage::NoWorld;
    Mat4 viewProjection;
    uint8_t localOwner = 0;   // 0 = unknown
    uint8_t localTeam = 0;    // 0 = unknown
    // Diagnostic snapshot. Filled on every return path so the overlay can
    // report the first failed stage without logging on every display frame.
    std::string diagnostic;
    int32_t registryCount = -1;
    uint32_t readableObjectCount = 0;
    uint32_t playerClassCount = 0;
    uint32_t validPlayerCount = 0;
    std::vector<Player> players;
};

class Game {
public:
    Game(const MemoryReader &memory, UnityApi &unity, uintptr_t unityBase);

    // One snapshot. Call on the Unity main thread only.
    Frame read(uint64_t nowMs, const ReadOptions &options);

private:
    template <typename T> T value(uintptr_t address) const;
    uintptr_t pointer(uintptr_t address) const;
    const std::string &classNameOf(uintptr_t object);
    bool isA(uintptr_t object, const char *name);
    uintptr_t child(uintptr_t object, size_t offset, const char *className);
    void elements(uintptr_t container, int maxCount, std::vector<uintptr_t> &out);
    void pointerArray(uintptr_t data, int count, std::vector<uintptr_t> &out) const;

    bool playerLoopKlass(uintptr_t &klass, std::string *diagnostic = nullptr);
    void findWorld();
    void readPlayer(uintptr_t object, Player &player, const ReadOptions &options);
    void readBones(uintptr_t view, Player &player);
    bool position(uintptr_t transform, Vec3 &out);
    void readNames(uint64_t nowMs);

    const MemoryReader &memory_;
    UnityApi &unity_;
    uintptr_t base_;

    uintptr_t world_ = 0;
    bool hostWorld_ = false;
    uint64_t worldCheckedMs_ = 0;
    std::string worldDiagnostic_ = "world scan has not run yet";

    std::unordered_map<uintptr_t, std::string> klassNames_;
    std::unordered_map<uint8_t, std::u16string> names_;
    uint64_t namesReadMs_ = 0;
};
