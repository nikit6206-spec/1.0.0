#pragma once
#include <cstddef>
#include <cstdint>

// Every build-dependent value of the project.
//
// Source: the Il2CppDumper output supplied as "120.zip" (dump.cs, il2cpp.h,
// script.json). Field offsets are from the object start. RVAs are relative to
// the UnityFramework image base (not file offsets, not runtime addresses).
//
// Obfuscated class names change with every game update. The comment after each
// name says how the class was identified, so it can be found again.
//
// [dump]      name, type and offset are stated by dump.cs / il2cpp.h
// [inherited] the offset is in the dump, but what the field MEANS comes from the
//             Pulsar source for the previous build; confirm in game

namespace cfg {

// ---- RVAs (script.json) ---------------------------------------------------
constexpr uintptr_t kPlayerLoopHelperTypeInfo = 194466192; // VContainer.Unity.PlayerLoopHelper_TypeInfo
constexpr uintptr_t kCameraGetMain            = 136460420; // UnityEngine.Camera$$get_main
constexpr uintptr_t kCameraWorldToCamera      = 136455768; // Camera$$get_worldToCameraMatrix_Injected
constexpr uintptr_t kCameraProjection         = 136456068; // Camera$$get_projectionMatrix_Injected
constexpr uintptr_t kTransformGetPosition     = 137157428; // Transform$$get_position_Injected

// UnityFramework LC_UUID of the build the dump was taken from. Empty = unset
// (the binary was not supplied). The on-screen status prints the live UUID.
constexpr const char *kExpectedUnityUuid = "";

// ---- Class names ----------------------------------------------------------
constexpr const char *kMatchWorld   = "kbo";  // sif,frh; holds ycu@0x40, ryp via mwe@0xC0
constexpr const char *kHostWorld    = "wep";  // ugk,frh; holds ycu@0x50 (lobby in Pulsar)
constexpr const char *kPlayer       = "pey";  // vtx,kwx<apv>; joq@0x70
constexpr const char *kBodyRoot     = "msw";  // part; PlayerBindings@0x38, Transforms@0x28/0x30
constexpr const char *kBoneView     = "pxc";  // part; CharacterBindings@0x30
constexpr const char *kWeaponry     = "dge";  // part; WeaponContext@0x30
constexpr const char *kWeapon       = "ghf";  // WeaponId@0x10
constexpr const char *kStats        = "joq";  // part; six ushorts
constexpr const char *kActor        = "nfu";  // uxm; byte id@0x13, List<gij>@0x28
constexpr const char *kActorProps   = "hhw";  // gij; strings@0x18/0x20/0x28
constexpr const char *kTransport    = "ryp";  // mwe; local actor@0xB0

// ---- il2cpp runtime layout (il2cpp.h) -------------------------------------
constexpr size_t kClassName       = 0x10;
constexpr size_t kClassNamespace  = 0x18;
constexpr size_t kClassStatics    = 0xB8;
constexpr size_t kArrayLength     = 0x18;
constexpr size_t kArrayData       = 0x20;
constexpr size_t kStringLength    = 0x10;
constexpr size_t kStringChars     = 0x14;
constexpr size_t kListItems       = 0x10; // List<T>._items
constexpr size_t kListSize        = 0x18; // List<T>._size
constexpr size_t kDictEntries     = 0x18;
constexpr size_t kDictCount       = 0x20;
constexpr size_t kDictEntryStride = 24;   // hash, next, int key, pad, pointer value
constexpr size_t kCachedPtr       = 0x10; // UnityEngine.Object.m_CachedPtr

// ---- VContainer player loop [dump] ----------------------------------------
constexpr size_t kRunnerQueue     = 0x10; // PlayerLoopRunner.runners (FreeList)
constexpr size_t kFreeListValues  = 0x18;
constexpr size_t kLoopItemEntries = 0x10; // *TickableLoopItem.entries
constexpr size_t kLoopItemDisposed= 0x20;

// ---- World -> players [dump] ----------------------------------------------
constexpr size_t kMatchWorldObjects = 0x40; // kbo -> ycu
constexpr size_t kHostWorldObjects  = 0x50; // wep -> ycu
constexpr size_t kObjectsRegistry   = 0x30; // ycu -> nxy
constexpr size_t kRegistryList      = 0x18; // nxy -> fqf<dwh>
constexpr size_t kFqfArray          = 0x10;
constexpr size_t kFqfCount          = 0x18;

// ---- Player ---------------------------------------------------------------
constexpr size_t kPlayerOwnerId  = 0x14; // [dump] NetObjectId@0x10 + OwnerId 0x4
constexpr size_t kPlayerParts    = 0x28; // [dump] eao
constexpr size_t kPartsList      = 0x10; // [dump] eao -> List<fum>
constexpr size_t kPlayerBodyRoot = 0x68; // [dump] kur (msw)
constexpr size_t kPlayerStats    = 0x70; // [dump] joq
constexpr size_t kPlayerTeam     = 0x90; // [inherited] byte
constexpr size_t kStatsHealth    = 0x10; // [inherited] first ushort of joq
constexpr size_t kBodyTransform  = 0x28; // [dump] msw -> Transform

// ---- Bones [dump] ----------------------------------------------------------
constexpr size_t kViewBindings   = 0x30; // pxc -> CharacterBindings
constexpr size_t kBindingsBones  = 0x20; // -> BonesDictionary
constexpr size_t kSerializedDict = 0x10; // SerializableDictionaryBase.m_dict

// ---- Weapon [dump] ----------------------------------------------------------
constexpr size_t kWeaponContext  = 0x30; // dge, struct held inline
constexpr size_t kActiveWeapon   = 0x50; // WeaponContext.ActiveWeapon
constexpr size_t kWeaponIdRaw    = 0x10; // ghf

// ---- Names and local player -------------------------------------------------
constexpr size_t kMatchSnapshots  = 0x30; // [dump] kbo -> uyo
constexpr size_t kHostSnapshots   = 0x60; // [dump] wep -> uyo
constexpr size_t kSnapshotBuffer  = 0x10; // [dump] uyo -> ufi<rgl>
constexpr size_t kBufferArray     = 0x18; // [dump] ufi -> rgl[]
constexpr size_t kSnapshotTick    = 0x18; // [inherited] rgl uint
constexpr size_t kSnapshotActors  = 0x28; // [dump] rgl -> iul<uxm>
constexpr size_t kIulArray        = 0x10;
constexpr size_t kIulCount        = 0x18;
constexpr size_t kActorId         = 0x13; // [inherited] byte
constexpr size_t kActorPropsList  = 0x28; // [dump] List<gij>
constexpr size_t kPropsNickname   = 0x18; // [inherited] string
constexpr size_t kMatchTransport  = 0xC0; // [dump] kbo -> mwe (ryp)
constexpr size_t kTransportActor  = 0xB0; // [dump] ryp -> uxm

} // namespace cfg
