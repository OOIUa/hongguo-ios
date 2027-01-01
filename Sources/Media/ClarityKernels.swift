// SPDX-License-Identifier: GPL-3.0-only

/// Native NV12, one read-only source and a distinct output for each plane.
/// Work in 8-bit code values so the thresholds have the same meaning on
/// both planes. There is no RGB conversion, geometric scaling or frame history.
enum ClarityKernels {
    static let source = #"""
    #include <metal_stdlib>
    using namespace metal;

    // Only bridge a weak step between two locally smooth regions. A ramp
    // already has a matching slope on both sides, so it needs no correction.
    inline float seamPull(float v, float same, float across, float beyond,
                          uint boundary, bool chroma) {
        if (boundary == 0u || (boundary & 3u) != 0u) return 0.0f;
        float jump = across - v;
        float side = abs(same - v) + abs(beyond - across);
        float confidence = smoothstep(1.0f, 5.0f, abs(jump) - side)
                         * (1.0f - smoothstep(9.0f, 20.0f, abs(jump)))
                         * (1.0f - smoothstep(2.0f, 9.0f, side));
        float strength = chroma ? 0.29f : ((boundary & 7u) == 0u ? 0.26f : 0.17f);
        return jump * confidence * strength;
    }

    inline float axisPull(float v, float m2, float m1, float p1, float p2,
                          uint position, bool chroma) {
        if ((position & 3u) == 0u) return seamPull(v, p1, m1, m2, position, chroma);
        return seamPull(v, m1, p1, p2, position + 1u, chroma);
    }

    inline float softWeight(float delta, bool chroma) {
        return 1.0f - smoothstep(3.0f, chroma ? 14.0f : 10.0f, abs(delta));
    }

    inline float restoreChannel(float v, float l, float r, float t, float b,
                                float ll, float rr, float tt, float bb,
                                uint x, uint y, bool chroma) {
        float horizontal = axisPull(v, ll, l, r, rr, x, chroma);
        float vertical = axisPull(v, tt, t, b, bb, y, chroma);
        float correction = clamp(horizontal + vertical, -4.0f, 4.0f);

        // Neighbor weights fall to zero across hard edges. Do not amplify
        // faint codec noise or apply sharpening to chroma.
        float wl = softWeight(l - v, chroma), wr = softWeight(r - v, chroma);
        float wt = softWeight(t - v, chroma), wb = softWeight(b - v, chroma);
        float noise = (wl * (l - v) + wr * (r - v) + wt * (t - v) + wb * (b - v))
                    / (1.5f + wl + wr + wt + wb);
        float lo = min(min(l, r), min(t, b));
        float hi = max(max(l, r), max(t, b));
        float strength = chroma ? 0.78f : 0.60f;
        float span = max(v, hi) - min(v, lo);
        if (!chroma) strength *= 1.0f - 0.8f * smoothstep(7.0f, 19.0f, span);
        float change = noise * strength + correction;
        if (!chroma) {
            // Mid-contrast detail only. Clamp to the local range to prevent
            // bright or dark outlines around subtitles and faces.
            float band = smoothstep(10.0f, 25.0f, span)
                       * (1.0f - smoothstep(55.0f, 90.0f, span));
            float detail = v - 0.25f * (l + r + t + b);
            change += clamp(detail * 0.22f, -2.0f, 2.0f) * band
                    * (1.0f - smoothstep(0.0f, 1.0f, abs(correction)));
        }
        return clamp(v + change, min(lo, v), max(hi, v));
    }

    inline float4 sampleCode(texture2d<float, access::read> inputPlane, uint2 pos, int dx, int dy) {
        int x = clamp(int(pos.x) + dx, 0, int(inputPlane.get_width()) - 1);
        int y = clamp(int(pos.y) + dy, 0, int(inputPlane.get_height()) - 1);
        return inputPlane.read(uint2(uint(x), uint(y))) * 255.0f;
    }

    inline void restorePlane(texture2d<float, access::read> inputPlane,
                             texture2d<float, access::write> outputPlane,
                             uint2 pos, bool chroma) {
        if (pos.x >= inputPlane.get_width() || pos.y >= inputPlane.get_height()) return;
        float4 v = sampleCode(inputPlane, pos, 0, 0);
        float4 l = sampleCode(inputPlane, pos, -1, 0), r = sampleCode(inputPlane, pos, 1, 0);
        float4 t = sampleCode(inputPlane, pos, 0, -1), b = sampleCode(inputPlane, pos, 0, 1);
        float4 ll = sampleCode(inputPlane, pos, -2, 0), rr = sampleCode(inputPlane, pos, 2, 0);
        float4 tt = sampleCode(inputPlane, pos, 0, -2), bb = sampleCode(inputPlane, pos, 0, 2);
        float4 result = v;
        result.x = restoreChannel(v.x, l.x, r.x, t.x, b.x, ll.x, rr.x, tt.x, bb.x, pos.x, pos.y, chroma);
        if (chroma) {
            result.y = restoreChannel(v.y, l.y, r.y, t.y, b.y, ll.y, rr.y, tt.y, bb.y, pos.x, pos.y, true);
        }
        outputPlane.write(result * (1.0f / 255.0f), pos);
    }

    kernel void clarityLuma(texture2d<float, access::read> inputPlane [[texture(0)]],
                            texture2d<float, access::write> outputPlane [[texture(1)]],
                            uint2 pos [[thread_position_in_grid]]) {
        restorePlane(inputPlane, outputPlane, pos, false);
    }

    kernel void clarityChroma(texture2d<float, access::read> inputPlane [[texture(0)]],
                              texture2d<float, access::write> outputPlane [[texture(1)]],
                              uint2 pos [[thread_position_in_grid]]) {
        restorePlane(inputPlane, outputPlane, pos, true);
    }
    """#
}
