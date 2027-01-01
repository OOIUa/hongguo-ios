// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import VideoToolbox

/// Ask the local processor for each exact input orientation. An HDMI display
/// mode or the SoC model does not establish support for any particular scale.
struct UpscaleCapabilities: View {
    private struct Row: Identifiable {
        var id: String { input }
        let input: String
        let landscape: String
        let portrait: String
    }
    @State private var rows: [Row] = []
    @State private var status = "正在读取本机支持的放大倍率…"

    var body: some View {
        VStack(alignment: .leading, spacing: 23) {
            Text("本机 AI 超分能力").font(.system(size: 54, weight: .heavy))
            Text(status).foregroundStyle(Palette.secondary)
            if !rows.isEmpty {
                line("输入尺寸", "横屏输出", "竖屏输出").foregroundStyle(Palette.peach)
                ForEach(rows) { row in
                    line(row.input, row.landscape, row.portrait)
                }
            }
            Text("竖屏列交换输入宽高。表中显示系统可选的最高倍率，输出上限为 4K。只列整帧超分。提前处理还能尝试分块放大，请在「增强测速」中查看实际输出。")
                .foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            Button("重新检测") { probe() }.buttonStyle(TVButtonStyle())
        }
        .font(.system(size: 28, weight: .medium))
        .frame(maxWidth: 1450, alignment: .leading)
        .onAppear { probe() }
    }

    private func line(_ name: String, _ wide: String, _ tall: String) -> some View {
        HStack(spacing: 32) {
            Text(name).frame(width: 320, alignment: .leading)
            Text(wide).frame(width: 480, alignment: .leading)
            Text(tall).frame(width: 480, alignment: .leading)
        }
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
    }

    private func probe() {
        rows = []
        #if compiler(>=6.2)
        if #available(tvOS 26, *) {
            typealias Scaler = VTLowLatencySuperResolutionScalerConfiguration
            guard Scaler.isSupported else {
                status = "当前设备或系统配置不支持低延迟 AI 超分，可试用清晰增强。"
                return
            }
            func output(_ width: Int, _ height: Int) -> String {
                let factors = Scaler.supportedScaleFactors(frameWidth: width, frameHeight: height)
                guard let plan = UpscalePlan.make(width: width, height: height, factors: factors) else {
                    return factors.isEmpty ? "不支持" : "无适用倍率"
                }
                return String(format: "%.3g×   %d × %d", Double(plan.scale), plan.width, plan.height)
            }
            let samples = [(640, 360), (640, 480), (854, 480), (960, 540), (1280, 720), (1920, 1080)]
            rows = samples.map { width, height in
                Row(input: "\(width) × \(height)", landscape: output(width, height), portrait: output(height, width))
            }
            status = "本机支持低延迟 AI 超分。以下结果由 VideoToolbox 返回，实际播放以当前片源为准。"
            return
        }
        #endif
        status = "检测需要 tvOS 26 或更高版本，以及使用相应 SDK 构建的应用。"
    }
}
