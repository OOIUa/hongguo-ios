// SPDX-License-Identifier: GPL-3.0-only
// The player item's timebase follows pause, seek and playback rate at display-link resolution.
import SwiftUI
import AVFoundation

struct DanmakuOverlay: UIViewRepresentable {
    let seriesID: String
    let episodeID: String
    let durationSeconds: Double
    let player: AVPlayer?
    let settings: DanmakuSettings
    let bandHeight: CGFloat

    final class Coordinator {
        var loader: DanmakuLoader?
        var seriesID: String?
        var episodeID: String?
        weak var item: AVPlayerItem?
        var seekObserver: NSObjectProtocol?

        func stopObserving() {
            if let seekObserver { NotificationCenter.default.removeObserver(seekObserver) }
            seekObserver = nil
            item = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> DanmakuView { DanmakuView() }

    func updateUIView(_ view: DanmakuView, context: Context) {
        let coordinator = context.coordinator
        view.configure(settings: settings, bandHeight: bandHeight)
        let durationMs = Int64(durationSeconds * 1000)
        let changedEpisode = coordinator.seriesID != seriesID || coordinator.episodeID != episodeID
        if changedEpisode {
            coordinator.loader = DanmakuLoader(repository: DanmakuAPI.repository, seriesID: seriesID, vid: episodeID,
                durationMs: durationMs, onFailure: { error in NSLog("Danmaku window failed: \(error)") })
            coordinator.seriesID = seriesID
            coordinator.episodeID = episodeID
        }
        guard let loader = coordinator.loader else { return }
        loader.durationMs = durationMs
        guard let item = player?.currentItem else {
            view.unbind()
            coordinator.stopObserving()
            return
        }
        guard changedEpisode || coordinator.item !== item else { return }
        coordinator.stopObserving()
        coordinator.item = item
        let positionMs: () -> Int64 = { [weak item] in
            guard let item else { return 0 }
            let time = item.timebase.map { CMTimebaseGetTime($0) } ?? item.currentTime()
            guard time.isNumeric else { return 0 }
            return max(0, time.convertScale(1000, method: .roundTowardZero).value)
        }
        view.bind(loader: loader, positionMs: positionMs) { position in
            Task.detached(priority: .utility) { await loader.loadUpTo(position) }
        }
        // AVPlayer also posts time-jump notifications when changing rate. Only a completed seek resets the overlay here.
        coordinator.seekObserver = NotificationCenter.default.addObserver(forName: .hongguoPlaybackSeekCompleted, object: item, queue: .main) { [weak view] _ in
            view?.seek(to: positionMs())
        }
    }

    static func dismantleUIView(_ view: DanmakuView, coordinator: Coordinator) {
        view.unbind()
        coordinator.stopObserving()
        coordinator.loader = nil
    }
}
