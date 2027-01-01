// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import SwiftUI
import Combine

/// The preview keeps real playback running during each export. It is local,
/// silent, and independent of the user's queue, history and network.
private final class BenchmarkSurface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
}

private struct BenchmarkPreview: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> BenchmarkSurface { BenchmarkSurface() }
    func updateUIView(_ view: BenchmarkSurface, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
    static func dismantleUIView(_ view: BenchmarkSurface, coordinator: ()) {
        (view.layer as? AVPlayerLayer)?.player = nil
    }
}

@MainActor
private final class BenchmarkRunner: ObservableObject {
    let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var work: Task<Void, Never>?
    @Published private(set) var running = false
    @Published private(set) var stage = "选择测试片和档位，比较单路与双路处理速度。"
    @Published private(set) var results: [String] = []
    @Published private(set) var currentHeat = EnhancementHeat.system
    @Published private(set) var report: EnhancementThermalGuard.Snapshot?
    private var thermalRun: EnhancementThermalGuard?

    // Keep the current device reading live, including while cooling down.
    // Freeze the last run's initial state, peak and changes after it ends.
    func refreshThermal() {
        guard let thermalRun else {
            let value = EnhancementHeat.system
            if value != currentHeat { currentHeat = value }
            return
        }
        let value = thermalRun.sample()
        if value.current != currentHeat { currentHeat = value.current }
        if value != report { report = value }
        if let reason = value.stopMessage {
            stage = reason
            if running { stop() }
        }
    }

    func reset() {
        guard !running else { return }
        report = nil
        results = []
        stage = "选择测试片和档位，比较单路与双路处理速度。"
    }

    func stop() {
        work?.cancel()
        player.pause()
    }

    func start(name: String, mode: EnhancementMode, rate: Float) {
        guard !running, let url = Bundle.main.url(forResource: name, withExtension: "mp4") else { return }
        results = []
        let thermal = EnhancementThermalGuard(.benchmark)
        thermalRun = thermal
        refreshThermal()
        guard report?.stopped == nil else {
            thermalRun = nil
            return
        }
        running = true
        stage = "正在启动本地播放…"
        player.isMuted = true
        player.defaultRate = rate
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        player.playImmediately(atRate: rate)
        work = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                player.pause()
                looper?.disableLooping()
                looper = nil
                player.removeAllItems()
                work = nil
                running = false
                refreshThermal()
                thermalRun = nil
            }
            do {
                for _ in 0..<100 {
                    if player.timeControlStatus == .playing && player.currentTime().seconds > 0.1 { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard player.timeControlStatus == .playing, player.currentTime().seconds > 0.1 else {
                    throw EnhancementFailure.input
                }
                var single: EnhancementSpeed?
                for jobs in 1...2 {
                    try Task.checkCancellation()
                    guard !thermal.blocked else { throw EnhancementFailure.tooHot }
                    let route = jobs == 1 ? "单路" : "双路"
                    stage = "正在测试" + route + " · 同时播放原片"
                    let before = playhead
                    let (label, speed) = try await Self.batch(url: url, jobs: jobs, mode: mode, thermal: thermal)
                    try Task.checkCancellation()
                    refreshThermal()
                    guard !thermal.blocked else { throw EnhancementFailure.tooHot }
                    let lag = speed.elapsed * Double(rate) - (playhead - before)
                    let behind = !lag.isFinite || lag > 0.45 || player.timeControlStatus != .playing
                    let status = behind ? "同时播放进度落后，建议减负" : speed.verdict(rate: Double(rate))
                    let line = String(format: "%@  ·  %@  ·  用时 %.2f 秒  ·  %.2f×  ·  %.1f 输入帧/秒",
                                      route, label, speed.elapsed, speed.factor, speed.framesPerSecond)
                    let detail = String(format: "估算 60 秒一集，首集需 %.1f 秒，平均每集 %.1f 秒  ·  %@",
                                        speed.firstMinuteSeconds, speed.secondsPerMinute, status)
                    results.append(line + "\n" + detail)
                    if let single {
                        let percent = (speed.factor / single.factor - 1) * 100
                        let useful = !behind && percent >= 10 && min(speed.factor, speed.clip / speed.first) >= Double(rate) * 1.25
                        let hot = thermal.sample().highest == .serious
                        let advice = hot ? "曾达 Serious，建议降温后复测" :
                            (useful ? "可试双路，留意长播温度" : "建议保留单路或降低档位")
                        stage = String(format: "双路总吞吐较单路 %+.0f%%  ·  %@", percent, advice)
                    } else {
                        single = speed
                        try await Task.sleep(for: .milliseconds(500))
                    }
                }
            } catch {
                let message = (error as? EnhancementFailure)?.errorDescription ?? "未完成，无法确认处理速度"
                stage = thermal.sample().stopMessage ??
                    (Task.isCancelled ? "已取消测速" : (results.isEmpty ? "单路" : "双路") + " · " + message)
            }
        }
    }

    // All six clips are exactly six seconds. Count full loops when comparing
    // presentation time with elapsed time. This is not a dropped-frame count.
    private var playhead: Double { Double(looper?.loopCount ?? 0) * 6 + player.currentTime().seconds }

    private struct Result: Sendable {
        let index: Int
        let movie: EnhancedMovie
        let time: Double
    }

    private static func batch(url: URL, jobs: Int, mode: EnhancementMode,
                              thermal: EnhancementThermalGuard) async throws -> (String, EnhancementSpeed) {
        let start = ProcessInfo.processInfo.systemUptime
        return try await withThrowingTaskGroup(of: Result.self) { group in
            for index in 0..<jobs {
                group.addTask(priority: .utility) {
                    let movie = try await EnhancementExport.make(url, mode: mode, thermal: thermal)
                    return Result(index: index, movie: movie, time: ProcessInfo.processInfo.systemUptime - start)
                }
            }
            var completed = [Result]()
            for try await result in group { completed.append(result) }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            guard let first = completed.first(where: { $0.index == 0 }), completed.count == jobs,
                  completed.allSatisfy({ $0.movie.label == first.movie.label }),
                  let speed = EnhancementSpeed(clip: first.movie.seconds, jobs: jobs, elapsed: elapsed,
                                               first: first.time, fps: first.movie.fps) else {
                throw EnhancementFailure.invalid
            }
            return (first.movie.label, speed)
        }
    }
}

struct EnhancementBenchmark: View {
    @EnvironmentObject private var store: Store
    @Environment(\.scenePhase) private var phase
    @StateObject private var test = BenchmarkRunner()
    @State private var size = 720
    @State private var portrait = true
    @State private var mode: EnhancementMode = EnhancementMode.available.contains(.ai) ? .ai : .clear

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("增强测速").font(.system(size: 54, weight: .heavy))
            Text(mode == .clear
                 ? "清晰增强保持原尺寸，减轻压缩噪点和色块。结果显示实际使用的处理方式，计时包括编码和写盘。"
                 : "每段 6 秒，24 fps。边播原片边处理，计入解码、增强、编码、写盘和检查时间。")
                .foregroundStyle(Palette.secondary)
            HStack(spacing: 28) {
                Group {
                    Button(portrait ? "竖屏" : "横屏") { portrait.toggle() }
                    Button("\(size)p") { size = size == 540 ? 720 : (size == 720 ? 1080 : 540) }
                    Button(mode.title) {
                        let options = EnhancementMode.available.filter { $0 != .original }
                        mode = options[((options.firstIndex(of: mode) ?? 0) + 1) % options.count]
                    }
                }
                .disabled(test.running)
                Button(test.running ? "取消测速" : "开始测速") {
                    if test.running { test.stop() }
                    else {
                        let name = (portrait ? "BenchTall" : "BenchWide") + String(size)
                        test.start(name: name, mode: mode, rate: store.speed)
                    }
                }
            }
            .buttonStyle(TVButtonStyle())
            thermalPanel
            HStack(alignment: .center, spacing: 48) {
                BenchmarkPreview(player: test.player)
                    .frame(width: 312, height: 176).background(.black).clipShape(RoundedRectangle(cornerRadius: 16))
                VStack(alignment: .leading, spacing: 20) {
                    Text(test.stage).foregroundStyle(Palette.peach)
                    let target = Double(store.speed)
                    Text(String(format: "播放 %.2f×  ·  建议总吞吐至少 %.2f×，首集也要赶得上", target, target * 1.25))
                    Text("短测不含网络等待。热状态偏高时系统可能降速。").foregroundStyle(Palette.secondary)
                }
            }
            ForEach(test.results, id: \.self) { result in
                Text(result).monospacedDigit().lineSpacing(8).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 27, weight: .medium))
        .frame(width: 1520, height: 820, alignment: .topLeading)
        .task {
            while !Task.isCancelled {
                test.refreshThermal()
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in test.refreshThermal() }
        .onChange(of: phase) { _, value in if value != .active { test.stop() } }
        .onChange(of: size) { _, _ in test.reset() }
        .onChange(of: portrait) { _, _ in test.reset() }
        .onChange(of: mode) { _, _ in test.reset() }
        .onDisappear { test.stop() }
    }

    private var thermalPanel: some View {
        let heat = test.currentHeat
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 40) {
                Label("当前  \(heat.name) · \(heat.description)", systemImage: "thermometer.medium")
                    .foregroundStyle(heat == .nominal || heat == .fair ? Color.white : Palette.peach)
                if let report = test.report {
                    Text("开始  \(report.initial.name)")
                    Text("峰值  \(report.highest.name)")
                }
                Spacer()
                Text("达到 Critical 停止").foregroundStyle(Palette.secondary)
            }
            Text(test.report.map { "热状态变化   " + $0.history } ?? "监测这台 Apple TV 的系统热状态，每 0.5 秒刷新。")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(Palette.secondary)
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 24).padding(.vertical, 16)
        .background(Palette.controlSurface, in: RoundedRectangle(cornerRadius: 16))
    }
}
