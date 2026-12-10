// SPDX-License-Identifier: GPL-3.0-only
// Ported from hongguo-android AppIcons.kt — 24x24 rounded vector tab bar icons (outline & filled variants)
// matching Android's bottom navigation bar (首页 / 发现 / 片单 / 我的).
import UIKit

enum AppTabIconKind: Hashable {
    case home
    case explore
    case videoLibrary
    case person
}

@MainActor
enum AppTabIcons {
    private static let size = CGSize(width: 24, height: 24)
    private static let strokeWidth: CGFloat = 1.72
    private static var cache: [CacheKey: UIImage] = [:]

    private struct CacheKey: Hashable {
        let kind: AppTabIconKind
        let filled: Bool
    }

    static func image(for kind: AppTabIconKind, selected: Bool, theme: AppTheme) -> UIImage {
        let filled = selected && theme != .warm
        let key = CacheKey(kind: kind, filled: filled)
        if let cached = cache[key] { return cached }
        let rendered = render(kind: kind, filled: filled).withRenderingMode(.alwaysTemplate)
        cache[key] = rendered
        return rendered
    }

    private static func render(kind: AppTabIconKind, filled: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let cg = context.cgContext
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            UIColor.black.setStroke()
            UIColor.black.setFill()

            switch (kind, filled) {
            case (.home, false):
                stroke(cg, path: roundedPolygon([
                    CGPoint(x: 12.0, y: 3.3),
                    CGPoint(x: 20.2, y: 9.8),
                    CGPoint(x: 20.2, y: 19.8),
                    CGPoint(x: 3.8, y: 19.8),
                    CGPoint(x: 3.8, y: 9.8),
                ], radius: { i in i == 0 ? 2.2 : (i == 1 || i == 4 ? 1.8 : 2.5) }))
                let door = UIBezierPath()
                door.move(to: CGPoint(x: 9.4, y: 19.8))
                door.addLine(to: CGPoint(x: 9.4, y: 15.2))
                door.addArc(withCenter: CGPoint(x: 12.0, y: 15.2), radius: 2.6, startAngle: .pi, endAngle: 0, clockwise: true)
                door.addLine(to: CGPoint(x: 14.6, y: 19.8))
                stroke(cg, path: door.cgPath)

            case (.home, true):
                let compound = CGMutablePath()
                compound.addPath(roundedPolygon([
                    CGPoint(x: 12.0, y: 2.8),
                    CGPoint(x: 20.8, y: 9.7),
                    CGPoint(x: 20.8, y: 20.4),
                    CGPoint(x: 3.2, y: 20.4),
                    CGPoint(x: 3.2, y: 9.7),
                ], radius: { i in i == 0 ? 2.6 : (i == 1 || i == 4 ? 2.0 : 3.0) }))
                compound.addPath(roundRect(left: 9.5, top: 14.4, right: 14.5, bottom: 20.5, radius: 2.2))
                fill(cg, path: compound, evenOdd: true)

            case (.explore, false):
                stroke(cg, path: circle(cx: 12.0, cy: 12.0, r: 8.9))
                stroke(cg, path: roundedPolygon([
                    CGPoint(x: 15.6, y: 8.4),
                    CGPoint(x: 13.7, y: 13.7),
                    CGPoint(x: 8.4, y: 15.6),
                    CGPoint(x: 10.3, y: 10.3),
                ], radius: { _ in 0.75 }))

            case (.explore, true):
                let compound = CGMutablePath()
                compound.addPath(circle(cx: 12.0, cy: 12.0, r: 9.5))
                compound.addPath(roundedPolygon([
                    CGPoint(x: 16.0, y: 8.0),
                    CGPoint(x: 13.9, y: 13.9),
                    CGPoint(x: 8.0, y: 16.0),
                    CGPoint(x: 10.1, y: 10.1),
                ], radius: { _ in 0.85 }))
                fill(cg, path: compound, evenOdd: true)

            case (.videoLibrary, false):
                stroke(cg, path: roundRect(left: 6.2, top: 3.5, right: 20.5, bottom: 17.8, radius: 3.1))
                stroke(cg, path: libraryStackBracket())
                fill(cg, path: roundedPolygon([
                    CGPoint(x: 11.3, y: 8.1),
                    CGPoint(x: 16.2, y: 10.65),
                    CGPoint(x: 11.3, y: 13.2),
                ], radius: { _ in 0.8 }), evenOdd: false)

            case (.videoLibrary, true):
                stroke(cg, path: libraryStackBracket(), width: 1.85)
                let compound = CGMutablePath()
                compound.addPath(roundRect(left: 5.8, top: 3.1, right: 20.9, bottom: 18.2, radius: 3.4))
                compound.addPath(roundedPolygon([
                    CGPoint(x: 11.1, y: 7.8),
                    CGPoint(x: 16.6, y: 10.65),
                    CGPoint(x: 11.1, y: 13.5),
                ], radius: { _ in 0.85 }))
                fill(cg, path: compound, evenOdd: true)

            case (.person, false):
                stroke(cg, path: circle(cx: 12.0, cy: 7.8, r: 3.7))
                let shoulders = UIBezierPath()
                shoulders.move(to: CGPoint(x: 4.7, y: 19.6))
                shoulders.addCurve(to: CGPoint(x: 12.0, y: 13.8),
                                   controlPoint1: CGPoint(x: 4.7, y: 15.8),
                                   controlPoint2: CGPoint(x: 7.9, y: 13.8))
                shoulders.addCurve(to: CGPoint(x: 19.3, y: 19.6),
                                   controlPoint1: CGPoint(x: 16.1, y: 13.8),
                                   controlPoint2: CGPoint(x: 19.3, y: 15.8))
                stroke(cg, path: shoulders.cgPath)

            case (.person, true):
                fill(cg, path: circle(cx: 12.0, cy: 7.6, r: 4.1), evenOdd: false)
                let body = UIBezierPath()
                body.move(to: CGPoint(x: 4.4, y: 19.1))
                body.addCurve(to: CGPoint(x: 12.0, y: 13.5),
                              controlPoint1: CGPoint(x: 4.4, y: 15.4),
                              controlPoint2: CGPoint(x: 7.8, y: 13.5))
                body.addCurve(to: CGPoint(x: 19.6, y: 19.1),
                              controlPoint1: CGPoint(x: 16.2, y: 13.5),
                              controlPoint2: CGPoint(x: 19.6, y: 15.4))
                body.addCurve(to: CGPoint(x: 17.7, y: 20.8),
                              controlPoint1: CGPoint(x: 19.6, y: 20.1),
                              controlPoint2: CGPoint(x: 18.8, y: 20.8))
                body.addLine(to: CGPoint(x: 6.3, y: 20.8))
                body.addCurve(to: CGPoint(x: 4.4, y: 19.1),
                              controlPoint1: CGPoint(x: 5.2, y: 20.8),
                              controlPoint2: CGPoint(x: 4.4, y: 20.1))
                body.close()
                fill(cg, path: body.cgPath, evenOdd: false)
            }
        }
    }

    private static func stroke(_ cg: CGContext, path: CGPath, width: CGFloat = 1.72) {
        cg.setLineWidth(width)
        cg.addPath(path)
        cg.strokePath()
    }

    private static func fill(_ cg: CGContext, path: CGPath, evenOdd: Bool) {
        cg.addPath(path)
        cg.fillPath(using: evenOdd ? .evenOdd : .winding)
    }

    private static func libraryStackBracket() -> CGPath {
        let path = UIBezierPath()
        path.move(to: CGPoint(x: 3.5, y: 8.2))
        path.addLine(to: CGPoint(x: 3.5, y: 17.6))
        path.addArc(withCenter: CGPoint(x: 6.6, y: 17.6), radius: 3.1, startAngle: .pi, endAngle: .pi / 2, clockwise: false)
        path.addLine(to: CGPoint(x: 16.0, y: 20.7))
        return path.cgPath
    }

    private static func roundRect(left: CGFloat, top: CGFloat, right: CGFloat, bottom: CGFloat, radius: CGFloat) -> CGPath {
        let width = right - left
        let height = bottom - top
        let clamped = min(radius, min(width, height) / 2)
        return UIBezierPath(roundedRect: CGRect(x: left, y: top, width: width, height: height), cornerRadius: clamped).cgPath
    }

    private static func circle(cx: CGFloat, cy: CGFloat, r: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2), transform: nil)
    }

    private static func roundedPolygon(_ points: [CGPoint], radius: (Int) -> CGFloat) -> CGPath {
        let path = CGMutablePath()
        let count = points.count
        for i in 0..<count {
            let prev = points[(i + count - 1) % count]
            let curr = points[i]
            let next = points[(i + 1) % count]
            let dPrev = hypot(prev.x - curr.x, prev.y - curr.y)
            let dNext = hypot(next.x - curr.x, next.y - curr.y)
            let r = min(radius(i), min(dPrev, dNext) * 0.46)
            let start = CGPoint(
                x: curr.x + (prev.x - curr.x) / dPrev * r,
                y: curr.y + (prev.y - curr.y) / dPrev * r
            )
            let end = CGPoint(
                x: curr.x + (next.x - curr.x) / dNext * r,
                y: curr.y + (next.y - curr.y) / dNext * r
            )
            if i == 0 { path.move(to: start) } else { path.addLine(to: start) }
            path.addQuadCurve(to: end, control: curr)
        }
        path.closeSubpath()
        return path
    }
}
