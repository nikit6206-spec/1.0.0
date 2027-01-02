#pragma once
#include <cmath>

// Unity conventions: left-handed world, +Y up, Matrix4x4 stored column-major
// (element (row, col) at col*4 + row). Projection is the OpenGL-style matrix
// Camera.projectionMatrix returns, clip +Y up.

struct Vec2 { float x = 0, y = 0; };
struct Vec3 { float x = 0, y = 0, z = 0; };
struct Mat4 { float m[16] = {0}; };

inline bool IsFinite(const Vec3 &v) {
    return std::isfinite(v.x) && std::isfinite(v.y) && std::isfinite(v.z);
}

// A position that can belong to something on a map. Exactly (0,0,0) is what a
// failed or unbound read looks like, so it is rejected too.
inline bool IsWorldPosition(const Vec3 &v) {
    if (!IsFinite(v)) return false;
    if (v.x == 0 && v.y == 0 && v.z == 0) return false;
    return std::fabs(v.x) < 20000.f && std::fabs(v.y) < 20000.f && std::fabs(v.z) < 20000.f;
}

inline bool IsFiniteMatrix(const Mat4 &a) {
    for (float f : a.m)
        if (!std::isfinite(f) || std::fabs(f) > 1e6f) return false;
    return true;
}

inline Mat4 Multiply(const Mat4 &a, const Mat4 &b) {
    Mat4 r;
    for (int row = 0; row < 4; ++row)
        for (int col = 0; col < 4; ++col) {
            float s = 0;
            for (int k = 0; k < 4; ++k) s += a.m[k * 4 + row] * b.m[col * 4 + k];
            r.m[col * 4 + row] = s;
        }
    return r;
}

// Returns false for points behind the camera.
inline bool WorldToScreen(const Mat4 &viewProj, const Vec3 &p, float width, float height, Vec2 &out) {
    const float *m = viewProj.m;
    const float x = m[0] * p.x + m[4] * p.y + m[8]  * p.z + m[12];
    const float y = m[1] * p.x + m[5] * p.y + m[9]  * p.z + m[13];
    const float w = m[3] * p.x + m[7] * p.y + m[11] * p.z + m[15];
    if (!(w > 0.01f)) return false;
    out.x = (x / w + 1.f) * 0.5f * width;
    out.y = (1.f - y / w) * 0.5f * height;
    return std::isfinite(out.x) && std::isfinite(out.y);
}

// Camera position out of a rigid world-to-camera matrix: -R^T * t.
inline Vec3 CameraPosition(const Mat4 &view) {
    const float *m = view.m;
    return Vec3{-(m[0] * m[12] + m[1] * m[13] + m[2]  * m[14]),
                -(m[4] * m[12] + m[5] * m[13] + m[6]  * m[14]),
                -(m[8] * m[12] + m[9] * m[13] + m[10] * m[14])};
}

inline float Distance(const Vec3 &a, const Vec3 &b) {
    const float x = a.x - b.x, y = a.y - b.y, z = a.z - b.z;
    return std::sqrt(x * x + y * y + z * z);
}
