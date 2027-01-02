#import <Foundation/Foundation.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>

#include <cstdio>
#include <cstring>

#include "Device.h"
#include "Offsets.h"

bool SelfMemory::read(uintptr_t address, void *out, size_t size) const {
    if (!address || !size) return false;
    vm_size_t got = 0;
    const kern_return_t kr = vm_read_overwrite(mach_task_self(), static_cast<vm_address_t>(address),
                                               static_cast<vm_size_t>(size),
                                               reinterpret_cast<vm_address_t>(out), &got);
    return kr == KERN_SUCCESS && got == size;
}

bool FindUnityImage(UnityImage &out, std::string *diagnostic) {
    const uint32_t imageCount = _dyld_image_count();
    uint32_t unityCandidates = 0;
    std::string lastCandidate = "<none>";
    for (uint32_t i = 0; i < imageCount; ++i) {
        const char *path = _dyld_get_image_name(i);
        if (!path || !std::strstr(path, "UnityFramework")) continue;
        ++unityCandidates;
        lastCandidate = path;
        if (!std::strstr(path, "/UnityFramework.framework/UnityFramework") &&
            !std::strstr(path, "/UnityFramework")) continue;

        const auto *header = reinterpret_cast<const mach_header_64 *>(_dyld_get_image_header(i));
        if (!header || header->magic != MH_MAGIC_64) {
            if (diagnostic) *diagnostic = "candidate=" + lastCandidate + " has invalid/non-64-bit Mach-O header";
            continue;
        }

        out = UnityImage{};
        out.base = reinterpret_cast<uintptr_t>(header);
        const intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const uint8_t *commandBytes = reinterpret_cast<const uint8_t *>(header + 1);
        const uint8_t *commandsEnd = commandBytes + header->sizeofcmds;
        const auto *command = reinterpret_cast<const load_command *>(commandBytes);
        bool malformedCommands = false;
        for (uint32_t c = 0; c < header->ncmds; ++c) {
            const uint8_t *commandAddress = reinterpret_cast<const uint8_t *>(command);
            if (commandAddress + sizeof(load_command) > commandsEnd ||
                command->cmdsize < sizeof(load_command) || commandAddress + command->cmdsize > commandsEnd) {
                malformedCommands = true;
                break;
            }
            if (command->cmd == LC_SEGMENT_64 && command->cmdsize >= sizeof(segment_command_64)) {
                const auto *segment = reinterpret_cast<const segment_command_64 *>(command);
                if (std::strncmp(segment->segname, "__TEXT", sizeof(segment->segname)) == 0) {
                    out.textStart = static_cast<uintptr_t>(segment->vmaddr + slide);
                    out.textEnd = out.textStart + static_cast<uintptr_t>(segment->vmsize);
                }
                // Unity puts generated code in an extra executable segment in
                // some builds; include the executable mapping in our code range.
                if ((segment->initprot & VM_PROT_EXECUTE) &&
                    std::strncmp(segment->segname, "__TEXT", sizeof(segment->segname)) != 0) {
                    const uintptr_t segmentEnd = static_cast<uintptr_t>(segment->vmaddr + slide + segment->vmsize);
                    if (segmentEnd > out.textEnd) out.textEnd = segmentEnd;
                }
            } else if (command->cmd == LC_UUID && command->cmdsize >= sizeof(uuid_command)) {
                const auto *uuid = reinterpret_cast<const uuid_command *>(command);
                NSUUID *value = [[NSUUID alloc] initWithUUIDBytes:uuid->uuid];
                out.uuid = value.UUIDString.UTF8String;
            }
            command = reinterpret_cast<const load_command *>(commandAddress + command->cmdsize);
        }

        if (malformedCommands) {
            if (diagnostic) *diagnostic = "candidate=" + lastCandidate + " has malformed Mach-O load commands";
            out = UnityImage{};
            continue;
        }
        if (!out.textStart) {
            if (diagnostic) *diagnostic = "candidate=" + lastCandidate + " has no __TEXT segment; loadCommands=" + std::to_string(header->ncmds);
            out = UnityImage{};
            continue;
        }
        if (diagnostic) {
            *diagnostic = "images=" + std::to_string(imageCount) +
                " UnityCandidates=" + std::to_string(unityCandidates) + " selected=" + lastCandidate;
        }
        return true;
    }

    if (diagnostic) {
        *diagnostic = "images=" + std::to_string(imageCount) +
            " UnityCandidates=" + std::to_string(unityCandidates) +
            " lastCandidate=" + lastCandidate + "; waiting for UnityFramework load";
    }
    return false;
}

std::string CheckUnityImage(const UnityImage &image) {
    if (cfg::kExpectedUnityUuid[0] && image.uuid != cfg::kExpectedUnityUuid)
        return std::string("UnityFramework UUID mismatch: expected=") + cfg::kExpectedUnityUuid +
            " actual=" + image.uuid;
    struct FunctionRVA { const char *name; uintptr_t value; };
    const FunctionRVA functions[] = {
        {"Camera.get_main", cfg::kCameraGetMain},
        {"Camera.get_worldToCameraMatrix", cfg::kCameraWorldToCamera},
        {"Camera.get_projectionMatrix", cfg::kCameraProjection},
        {"Transform.get_position", cfg::kTransformGetPosition},
    };
    for (const FunctionRVA &function : functions) {
        const uintptr_t at = image.base + function.value;
        if (at < image.textStart || at >= image.textEnd || (at & 3)) {
            return std::string(function.name) + " RVA 0x" + [&] {
                char buffer[32];
                std::snprintf(buffer, sizeof(buffer), "%llx", (unsigned long long)function.value);
                return std::string(buffer);
            }() + " resolves outside UnityFramework executable text [0x" + [&] {
                char buffer[32];
                std::snprintf(buffer, sizeof(buffer), "%llx", (unsigned long long)image.textStart);
                return std::string(buffer);
            }() + ",0x" + [&] {
                char buffer[32];
                std::snprintf(buffer, sizeof(buffer), "%llx", (unsigned long long)image.textEnd);
                return std::string(buffer);
            }() + ")";
        }
    }
    return "";
}

// il2cpp passes a trailing const MethodInfo*; non-generic methods ignore it.
// An il2cpp exception unwinds as a C++ exception, hence the catch blocks.
uintptr_t DeviceUnity::mainCamera() {
    using Fn = void *(*)(const void *);
    try {
        return reinterpret_cast<uintptr_t>(reinterpret_cast<Fn>(base_ + cfg::kCameraGetMain)(nullptr));
    } catch (...) {
        return 0;
    }
}

bool DeviceUnity::cameraMatrices(uintptr_t native, Mat4 &view, Mat4 &projection) {
    using Fn = void (*)(intptr_t, Mat4 *, const void *);
    try {
        reinterpret_cast<Fn>(base_ + cfg::kCameraWorldToCamera)(static_cast<intptr_t>(native), &view, nullptr);
        reinterpret_cast<Fn>(base_ + cfg::kCameraProjection)(static_cast<intptr_t>(native), &projection, nullptr);
        return true;
    } catch (...) {
        return false;
    }
}

bool DeviceUnity::transformPosition(uintptr_t native, Vec3 &out) {
    using Fn = void (*)(intptr_t, Vec3 *, const void *);
    try {
        reinterpret_cast<Fn>(base_ + cfg::kTransformGetPosition)(static_cast<intptr_t>(native), &out, nullptr);
        return true;
    } catch (...) {
        return false;
    }
}
