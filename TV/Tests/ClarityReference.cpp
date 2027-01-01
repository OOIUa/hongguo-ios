// SPDX-License-Identifier: GPL-3.0-only
// CPU shim for the exact scalar shader source. No Metal device is emulated.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <vector>

using std::abs;
using std::min;
using std::max;
using std::clamp;
using uint = unsigned int;
struct uint2 {
    uint x, y;
    uint2(uint x, uint y): x(x), y(y) {}
};
struct float4 {
    float x, y, z, w;
    float4 operator*(float scale) const { return {x*scale,y*scale,z*scale,w*scale}; }
};
inline float smoothstep(float lower, float upper, float x) {
    const float t = clamp((x - lower) / (upper - lower), 0.0f, 1.0f);
    return t*t*(3.0f - 2.0f*t);
}
enum class PlaneAccess { read, write };
template <class T, PlaneAccess A>
struct texture2d {
    unsigned char *data;
    uint width, height, channels;
    uint get_width() const { return width; }
    uint get_height() const { return height; }
    size_t offset(uint2 pos) const {
        if (pos.x >= width || pos.y >= height) std::abort();
        return (size_t(pos.y) * width + pos.x) * channels;
    }
    float4 read(uint2 pos) const {
        static_assert(A == PlaneAccess::read);
        const auto c = data + offset(pos);
        return { c[0]/255.0f, channels == 2 ? c[1]/255.0f : 0.0f, 0, 1 };
    }
    void write(float4 value, uint2 pos) {
        static_assert(A == PlaneAccess::write);
        auto c = data + offset(pos);
        c[0] = static_cast<unsigned char>(std::lround(clamp(value.x, 0.0f, 1.0f)*255));
        if (channels == 2) c[1] = static_cast<unsigned char>(std::lround(clamp(value.y, 0.0f, 1.0f)*255));
    }
};
#include "ClarityKernels.inc"

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    int width = std::atoi(argv[1]), height = std::atoi(argv[2]);
    if (min(width, height)<2 || max(width,height)>4096 || (width|height)&1) return 2;
    std::vector<unsigned char> src(width*height*3/2), dst(src.size());
    while (true) {
        size_t n = std::fread(src.data(), 1, src.size(), stdin);
        if (!n && std::feof(stdin)) return 0;
        if (n != src.size()) return 3;
        for (uint plane: {0u, 1u}) {
            auto offset = plane * width * height;
            uint w = width >> plane, h = height >> plane;
            texture2d<float, PlaneAccess::read> in{src.data()+offset, w, h, plane+1};
            texture2d<float, PlaneAccess::write> out{dst.data()+offset, w, h, plane+1};
            for (uint y=0; y<((h+15)/16)*16; ++y) {
                for (uint x=0; x<((w+15)/16)*16; ++x) {
                    if (plane) clarityChroma(in,out,uint2(x,y));
                    else clarityLuma(in,out,uint2(x,y));
                }
            }
        }
        if (std::fwrite(dst.data(), 1, dst.size(), stdout) != dst.size()) return 4;
    }
}
