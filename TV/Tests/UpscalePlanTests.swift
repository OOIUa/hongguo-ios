// SPDX-License-Identifier: GPL-3.0-only

extension TVCoreTests {
    static func upscaleTests() {
        func check(_ w: Int, _ h: Int, _ factors: [Float], _ scale: Float, _ outW: Int, _ outH: Int) {
            let plan = UpscalePlan.make(width: w, height: h, factors: factors)
            expect(plan == UpscalePlan(scale: scale, width: outW, height: outH), "landscape scale \(w)×\(h)")
            let portrait = UpscalePlan.make(width: h, height: w, factors: factors.reversed())
            expect(portrait == UpscalePlan(scale: scale, width: outH, height: outW), "portrait scale \(h)×\(w)")
        }

        check(640, 480, [2], 2, 1280, 960)
        check(1280, 720, [1.5, 2], 2, 2560, 1440)
        check(1280, 720, [4, 3, 1.5, 3, 2], 3, 3840, 2160)
        check(1920, 1080, [2, 3, 1.5], 2, 3840, 2160)
        check(2560, 1440, [1.5, 2], 1.5, 3840, 2160)
        check(2880, 1620, [4.0 / 3.0], 4.0 / 3.0, 3840, 2160)
        check(1920, 800, [.nan, .infinity, 2, .greatestFiniteMagnitude], 2, 3840, 1600)
        check(1080, 1080, [3, 2], 2, 2160, 2160)
        check(1440, 1080, [2, 2.5], 2, 2880, 2160)

        expect(UpscalePlan.make(width: 1280, height: 720, factors: []) == nil, "unsupported device or size")
        expect(UpscalePlan.make(width: 1920, height: 1080, factors: [3]) == nil, "avoid over-UHD model pass")
        expect(UpscalePlan.make(width: 640, height: 480,
                                factors: [.nan, -.infinity, .greatestFiniteMagnitude, -2, 0, 0.5, 1, 1.00001]) == nil,
               "discard invalid, unsupported or ineffectual scales")
        expect(UpscalePlan.make(width: 854, height: 480, factors: [1.5, 1.25]) == nil,
               "reject odd and fractional output sizes")
        for (w, h) in [(0, 720), (-2, 480), (640, 479), (Int.max, Int.max), (3840, 2160), (4096, 1716), (2160, 2160)] {
            expect(UpscalePlan.make(width: w, height: h, factors: [2]) == nil, "invalid or UHD source")
            expect(UpscalePlan.make(width: h, height: w, factors: [2]) == nil, "invalid or UHD portrait source")
        }
        print("PASS  UHD bounds, portrait/landscape, device scale choices and native fallback")
    }
}
