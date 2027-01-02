#pragma once
// iOS implementations of the two Game interfaces.
#include <string>

#include "Game.h"

// Reads through the kernel, so a bad pointer is an error instead of a crash.
struct SelfMemory final : MemoryReader {
    bool read(uintptr_t address, void *out, size_t size) const override;
};

struct UnityImage {
    uintptr_t base = 0;
    uintptr_t textStart = 0, textEnd = 0;
    std::string uuid;
};

// False while UnityFramework is not loaded.
bool FindUnityImage(UnityImage &out, std::string *diagnostic = nullptr);

// Empty string when every RVA lands in code and the UUID (if pinned) matches,
// otherwise the reason to stay disabled.
std::string CheckUnityImage(const UnityImage &image);

class DeviceUnity final : public UnityApi {
public:
    explicit DeviceUnity(uintptr_t base) : base_(base) {}
    uintptr_t mainCamera() override;
    bool cameraMatrices(uintptr_t native, Mat4 &view, Mat4 &projection) override;
    bool transformPosition(uintptr_t native, Vec3 &out) override;

private:
    uintptr_t base_;
};
