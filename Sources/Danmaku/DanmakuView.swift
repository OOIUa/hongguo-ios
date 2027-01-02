// SPDX-License-Identifier: GPL-3.0-only
// Adapted from hongguo-android's DanmakuView (PRs #13 and #16).
import UIKit

final class DanmakuView: UIView {
    private struct Active {
        let display: DanmakuDisplay
        var text: NSAttributedString
        var textImage: UIImage?
        let badge: String?
        var textWidth: CGFloat
        var width: CGFloat
        var track: Int
        var anchorMs: Int64
    }

    private var active: [Active] = []
    private var loader: DanmakuLoader?
    private var positionMs: () -> Int64 = { 0 }
    private var needMore: (Int64) -> Void = { _ in }
    private var lastPumpAt: TimeInterval = 0
    private var trackPicker = DanmakuTracks()
    private var lastEmitMs: Int64 = 0
    private var earliestAnchorMs: Int64 = 0
    private var bufferedCount = 0
    private var displayLink: CADisplayLink?
    private var emojiPackObserver: NSObjectProtocol?
    private let emojiPack: DanmakuEmojiPack

    @MainActor
    private final class DisplayLinkProxy: NSObject {
        weak var owner: DanmakuView?
        init(_ owner: DanmakuView) { self.owner = owner }
        @objc func tick() { owner?.stepFrame() }
    }

    private var settings = DanmakuSettings()
    private var font = UIFont.systemFont(ofSize: 18 * DanmakuPrefs.fontScale(DanmakuPrefs.fontDefault))
    private var textAttributes: [NSAttributedString.Key: Any] = [:]
    private var badgeImages: [String: UIImage] = [:]
    private var emojiImages: [String: UIImage] = [:]
    private var textOpacity: CGFloat { CGFloat(settings.opacity) / 100 }
    private var textInset: CGFloat { ceil(font.pointSize / 3) }
    private var badgeGap: CGFloat { font.pointSize / 3 }
    private var minimumGap: CGFloat { DanmakuPrefs.gap(settings.density) }
    private var pitch: CGFloat { font.lineHeight * DanmakuPrefs.linePitch(settings.density) }
    private var tracks = 1
    private var bandHeight: CGFloat = 0
    private var laidOutSize: CGSize = .zero
    private let baseCrossMs: Double
    private var crossMs: Double

    init(crossMs: Double = 9_000, emojiPack: DanmakuEmojiPack = .shared) {
        baseCrossMs = crossMs
        self.crossMs = crossMs
        self.emojiPack = emojiPack
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        isHidden = true
        updateTextStyle()
        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitDisplayScale.self]) { (view: DanmakuView, _: UITraitCollection) in
                view.updateDisplayScale()
            }
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("unsupported") }

    deinit {
        displayLink?.invalidate()
        if let emojiPackObserver { NotificationCenter.default.removeObserver(emojiPackObserver) }
    }

    func configure(settings: DanmakuSettings, bandHeight: CGFloat) {
        guard self.settings != settings || self.bandHeight != bandHeight else { return }
        let previous = self.settings
        self.settings = settings
        self.bandHeight = bandHeight
        let now = positionMs()
        if previous.speed != settings.speed {
            let oldCrossMs = crossMs
            crossMs = max(1, baseCrossMs * DanmakuPrefs.speedScale(settings.speed))
            for index in active.indices {
                let elapsed = Double(now - active[index].anchorMs)
                active[index].anchorMs = now - Int64((elapsed * crossMs / oldCrossMs).rounded())
            }
        }
        let styleChanged = previous.font != settings.font || previous.effect != settings.effect || previous.opacity != settings.opacity
        if styleChanged { updateTextStyle() }
        if previous.blockedWords != settings.blockedWords && !settings.blockedWords.isEmpty {
            active.removeAll { DanmakuPrefs.isBlocked($0.display.source.text, words: settings.blockedWords) }
        }
        layoutTracks(at: now, restyle: styleChanged)
        if previous.mergeDuplicates != settings.mergeDuplicates, let loader {
            // Reuse the same episode buffer even while paused. Do not seek or reload the network.
            active.removeAll(keepingCapacity: true)
            bufferedCount = 0
            showFrame(loader, from: max(earliestAnchorMs, now - Int64(crossMs)), to: now)
        }
        setNeedsDisplay()
    }

    private func updateTextStyle() {
        font = .systemFont(ofSize: 18 * DanmakuPrefs.fontScale(settings.font))
        textAttributes = [.font: font, .foregroundColor: UIColor.white.withAlphaComponent(textOpacity)]
        if settings.effect == DanmakuPrefs.effectShadow {
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(textOpacity)
            shadow.shadowBlurRadius = font.pointSize / 6
            shadow.shadowOffset = .zero
            textAttributes[.shadow] = shadow
        }
        badgeImages.removeAll(keepingCapacity: true)
        emojiImages.removeAll(keepingCapacity: true)
    }

    func bind(loader: DanmakuLoader, positionMs: @escaping () -> Int64, needMore: @escaping (Int64) -> Void) {
        unbind()
        self.loader = loader
        self.positionMs = positionMs
        self.needMore = needMore
        lastEmitMs = positionMs()
        earliestAnchorMs = max(0, lastEmitMs - Int64(crossMs))
        bufferedCount = 0
        lastPumpAt = ProcessInfo.processInfo.systemUptime
        emojiPackObserver = NotificationCenter.default.addObserver(
            forName: DanmakuEmojiPack.didUpdateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isHidden else { return }
                self.emojiImages.removeAll(keepingCapacity: true)
                self.layoutTracks(at: self.positionMs(), restyle: true)
                self.setNeedsDisplay()
            }
        }
        emojiPack.prepareIfNeeded()
        let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
        isHidden = false
        // UIKit retains the last drawing across hide/show. Empty frames skip redraws in stepFrame().
        setNeedsDisplay()
        needMore(lastEmitMs)
    }

    func unbind() {
        displayLink?.invalidate()
        displayLink = nil
        if let emojiPackObserver { NotificationCenter.default.removeObserver(emojiPackObserver) }
        emojiPackObserver = nil
        loader = nil
        needMore = { _ in }
        positionMs = { 0 }
        active.removeAll()
        badgeImages.removeAll()
        emojiImages.removeAll()
        isHidden = true
    }

    func seek(to position: Int64) {
        active.removeAll()
        lastEmitMs = position
        earliestAnchorMs = position
        bufferedCount = 0
        needMore(position)
        setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutSize else { return }
        layoutTracks(at: positionMs(), restyle: false)
        setNeedsDisplay()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17.0), previousTraitCollection?.displayScale != traitCollection.displayScale {
            updateDisplayScale()
        }
    }

    private func updateDisplayScale() {
        layoutTracks(at: positionMs(), restyle: true)
        setNeedsDisplay()
    }

    /// The original anchor preserves crossing progress at the new width. Only discard a comment if
    /// it has actually left the screen or all available tracks would collide after the resize.
    private func layoutTracks(at now: Int64, restyle: Bool) {
        laidOutSize = bounds.size
        guard bounds.width > 0, bounds.height > 0 else { return }
        tracks = DanmakuLayout.trackCount(band: min(bandHeight, bounds.height), pitch: pitch)
        let carried = active.sorted { $0.anchorMs > $1.anchorMs }
        active.removeAll(keepingCapacity: true)
        for var item in carried {
            if restyle {
                item.text = styled(item.display.text)
                let size = item.text.size()
                item.textWidth = size.width
                item.textImage = rasterized(item.text, size: size)
                item.width = totalWidth(textWidth: item.textWidth, badge: item.badge)
            }
            let left = x(item, now)
            guard left + item.width >= 0 else { continue }
            if let track = freeTrack(left: left, width: item.width, at: now, preferring: item.track) {
                item.track = track
                active.append(item)
            }
        }
    }

    /// Negative stroke width draws fill and outline in one pass. Official CDN emoji attachments and
    /// Unicode bitmap emoji only receive the fill/shadow attributes. Prepare these runs on emission
    /// or a settings change, not on every frame.
    private func styled(_ rawText: String) -> NSAttributedString {
        let segments = DanmakuEmoji.tokenize(rawText) { emojiPack.imageName(for: $0) }
        let result = NSMutableAttributedString()
        let iconSize = font.pointSize * 1.15
        let iconY = (font.capHeight - iconSize) / 2
        let strokeAttrs: [NSAttributedString.Key: Any]? = settings.effect == DanmakuPrefs.effectStroke
            ? [.strokeWidth: -max(1, font.pointSize / 14), .strokeColor: UIColor.black.withAlphaComponent(textOpacity)]
            : nil

        for segment in segments {
            switch segment {
            case .text(let run):
                result.append(styledTextRun(run, strokeAttrs: strokeAttrs))
            case .image(let imageName, let code):
                if let image = emojiAttachmentImage(imageName, iconSize: iconSize) {
                    let attachment = NSTextAttachment()
                    attachment.image = image
                    attachment.bounds = CGRect(x: 0, y: iconY, width: image.size.width, height: iconSize)
                    let token = NSMutableAttributedString(attachment: attachment)
                    token.addAttributes(textAttributes, range: NSRange(location: 0, length: token.length))
                    result.append(token)
                } else {
                    result.append(styledTextRun(DanmakuEmoji.display("[\(code)]"), strokeAttrs: strokeAttrs))
                }
            }
        }
        return result
    }

    // Rasterize only admitted comments. Very long labels keep the direct drawing path
    // so a single incoming string cannot allocate an unbounded bitmap.
    private func rasterized(_ text: NSAttributedString, size: CGSize) -> UIImage? {
        let inset = textInset
        let canvas = CGSize(width: ceil(size.width) + 2 * inset, height: ceil(size.height) + 2 * inset)
        let scale = max(1, traitCollection.displayScale)
        let width = ceil(canvas.width * scale)
        let height = ceil(canvas.height * scale)
        guard width <= 4096, height <= 4096, width * height <= 512 * 1024 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: canvas, format: format).image { _ in
            text.draw(at: CGPoint(x: inset, y: inset))
        }
    }

    private func styledTextRun(_ run: String, strokeAttrs: [NSAttributedString.Key: Any]?) -> NSAttributedString {
        let piece = NSMutableAttributedString(string: run, attributes: textAttributes)
        if let strokeAttrs {
            piece.addAttributes(strokeAttrs, range: NSRange(location: 0, length: piece.length))
            for emoji in DanmakuEmoji.emojiRanges(in: run) {
                piece.removeAttribute(.strokeWidth, range: NSRange(emoji, in: run))
            }
        }
        return piece
    }

    /// Renders one official CDN PNG icon scaled to the current font size and opacity, cached until style changes.
    private func emojiAttachmentImage(_ imageName: String, iconSize: CGFloat) -> UIImage? {
        if let cached = emojiImages[imageName] { return cached }
        guard let data = emojiPack.pngData(for: imageName), let source = UIImage(data: data) else { return nil }
        let pad = max(1, font.pointSize * 0.06)
        let size = CGSize(width: iconSize + pad * 2, height: iconSize)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            source.draw(in: CGRect(x: pad, y: 0, width: iconSize, height: iconSize),
                        blendMode: .normal, alpha: textOpacity)
        }
        emojiImages[imageName] = rendered
        return rendered
    }

    private func totalWidth(textWidth: CGFloat, badge: String?) -> CGFloat {
        guard let badge else { return textWidth }
        return textWidth + badgeGap + badgeImage(badge).size.width
    }

    private func x(_ item: Active, _ now: Int64) -> CGFloat {
        DanmakuLayout.left(width: bounds.width, positionMs: now, anchorMs: item.anchorMs, crossingMs: crossMs)
    }

    @objc private func stepFrame() {
        guard let loader, bounds.width > 0 else { return }
        let now = positionMs()
        if now < lastEmitMs - 250 || now > lastEmitMs + 1000 {
            seek(to: now)
            return
        }
        // A page may arrive after playback has paused. Show still-visible comments at
        // their original anchors without redrawing unchanged frames while paused.
        if now > lastEmitMs || (now == lastEmitMs && loader.bufferedCount != bufferedCount) {
            let wasVisible = !active.isEmpty
            active.removeAll { x($0, now) + $0.width < 0 }
            showFrame(loader, from: lastEmitMs, to: now)
            if wasVisible || !active.isEmpty { setNeedsDisplay() }
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        if uptime - lastPumpAt >= 1 {
            lastPumpAt = uptime
            needMore(now)
        }
    }

    private func showFrame(_ loader: DanmakuLoader, from: Int64, to now: Int64) {
        let earliest = max(earliestAnchorMs, now - Int64(crossMs))
        let frame = loader.read(fromMs: from, toMs: now, lateFromMs: earliest, previousCount: bufferedCount,
                                mergeDuplicates: settings.mergeDuplicates)
        bufferedCount = frame.count
        if frame.replaceVisible {
            // A late page may change a merged group. Preserve unaffected tracks and anchors.
            active.removeAll { !frame.comments.contains($0.display) }
        }
        for display in frame.comments {
            if frame.replaceVisible && active.contains(where: { $0.display == display }) { continue }
            emit(display, at: now)
        }
        lastEmitMs = now
    }

    private func emit(_ display: DanmakuDisplay, at now: Int64) {
        let comment = display.source
        guard !DanmakuPrefs.isBlocked(comment.text, words: settings.blockedWords) else { return }
        let text = styled(display.text)
        let size = text.size()
        let textWidth = size.width
        let badge = DanmakuBadge.label(comment.diggCount)
        let width = totalWidth(textWidth: textWidth, badge: badge)
        let left = DanmakuLayout.left(width: bounds.width, positionMs: now, anchorMs: comment.offsetMs, crossingMs: crossMs)
        guard let track = freeTrack(left: left, width: width, at: now) else { return }
        active.append(Active(display: display, text: text, textImage: rasterized(text, size: size),
                             badge: badge, textWidth: textWidth, width: width, track: track, anchorMs: comment.offsetMs))
    }

    private func freeTrack(left: CGFloat, width: CGFloat, at now: Int64, preferring preferred: Int? = nil) -> Int? {
        func available(_ track: Int) -> Bool {
            !active.contains { item in
                guard item.track == track else { return false }
                let otherLeft = x(item, now)
                return otherLeft < left + width + minimumGap && left < otherLeft + item.width + minimumGap
            }
        }
        if let preferred, preferred < tracks, available(preferred) { return preferred }
        return trackPicker.pick(count: tracks, available: available)
    }

    override func draw(_ rect: CGRect) {
        let now = positionMs()
        for item in active {
            let left = x(item, now)
            guard left <= bounds.width, left + item.width >= 0 else { continue }
            // NSAttributedString.draw(at:) takes the top left of its line, including the first row at y = 0.
            let top = CGFloat(item.track) * pitch
            let origin = CGPoint(x: left, y: top)
            if let image = item.textImage {
                image.draw(at: CGPoint(x: left - textInset, y: top - textInset))
            } else {
                item.text.draw(at: origin)
            }
            if let badge = item.badge {
                let image = badgeImage(badge)
                let badgeOrigin = CGPoint(x: left + item.textWidth + badgeGap, y: top + (font.lineHeight - image.size.height) / 2)
                image.draw(at: badgeOrigin, blendMode: .normal, alpha: textOpacity)
            }
        }
    }

    /// Reuse each badge bitmap across frames. It participates in track collisions at its drawn width.
    private func badgeImage(_ label: String) -> UIImage {
        if let image = badgeImages[label] { return image }
        let unit = font.pointSize / 18
        let badgeFont = UIFont.systemFont(ofSize: font.pointSize * 0.82)
        let attributes: [NSAttributedString.Key: Any] = [.font: badgeFont, .foregroundColor: UIColor.white]
        let labelSize = (label as NSString).size(withAttributes: attributes)
        let boxHeight = font.pointSize * 0.9
        let iconSize = boxHeight * 0.82
        let boxWidth = 8 * unit + iconSize + 2 * unit + labelSize.width
        let inset = 2 * unit
        let size = CGSize(width: ceil(boxWidth + 2 * inset), height: ceil(max(labelSize.height, boxHeight) + 2 * inset))
        let image = UIGraphicsImageRenderer(size: size).image { renderer in
            let context = renderer.cgContext
            let box = CGRect(x: inset, y: (size.height - boxHeight) / 2, width: boxWidth, height: boxHeight)
            let border = UIBezierPath(roundedRect: box, cornerRadius: 3 * unit)
            if settings.effect == DanmakuPrefs.effectStroke {
                UIColor.black.setStroke()
                border.lineWidth = 2 * unit
                border.stroke()
            } else if settings.effect == DanmakuPrefs.effectShadow {
                context.setShadow(offset: .zero, blur: inset, color: UIColor.black.cgColor)
            }
            UIColor.white.setStroke()
            border.lineWidth = unit
            border.stroke()
            let icon = UIImage(systemName: "hand.thumbsup")?.withTintColor(.white, renderingMode: .alwaysOriginal)
            let iconFrame = CGRect(x: box.minX + 4 * unit, y: box.midY - iconSize / 2, width: iconSize, height: iconSize)
            let labelPoint = CGPoint(x: iconFrame.maxX + 2 * unit, y: box.midY - labelSize.height / 2)
            if settings.effect == DanmakuPrefs.effectStroke {
                let darkIcon = icon?.withTintColor(.black, renderingMode: .alwaysOriginal)
                darkIcon?.draw(in: iconFrame.insetBy(dx: -unit / 2, dy: -unit / 2))
                (label as NSString).draw(at: labelPoint, withAttributes: [.font: badgeFont, .strokeColor: UIColor.black, .strokeWidth: 4])
            }
            icon?.draw(in: iconFrame)
            (label as NSString).draw(at: labelPoint, withAttributes: attributes)
        }
        badgeImages[label] = image
        return image
    }
}
