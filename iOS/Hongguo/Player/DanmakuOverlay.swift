import AVFoundation
import HongguoCore
import SwiftUI
import UIKit

/// Scrolling bullet-comment overlay. Each comment is placed into a lane once
/// (a deterministic greedy layout that avoids overlap); every display-link tick
/// only *moves* the reused labels, derived from the player's own clock. The text
/// is rasterized once per label, so scrolling stays smooth at the display's native
/// refresh (up to 120 Hz) instead of re-shaping text every frame like a Canvas.
struct DanmakuOverlay: UIViewRepresentable {
    let comments: [DanmakuComment]
    let player: AVPlayer
    var fontScale: Double = 1.0
    var opacity: Double = 0.9
    var density: Double = 1.0
    var speed: Double = 1.0

    func makeUIView(context: Context) -> DanmakuHostView {
        let view = DanmakuHostView()
        view.player = player
        view.apply(fontScale: fontScale, opacity: opacity, density: density, speed: speed)
        view.setComments(comments)
        return view
    }

    func updateUIView(_ view: DanmakuHostView, context: Context) {
        view.player = player
        view.apply(fontScale: fontScale, opacity: opacity, density: density, speed: speed)
        view.setComments(comments)
    }

    static func dismantleUIView(_ view: DanmakuHostView, coordinator: ()) {
        view.stop()
    }
}

@MainActor
final class DanmakuHostView: UIView {
    weak var player: AVPlayer?

    private struct Placed { let lane: Int; let spawn: Double; let estimatedWidth: CGFloat; let text: String }

    private var comments: [DanmakuComment] = []
    private var placed: [Placed] = []
    private var fontScale = 1.0, opacity = 0.9, density = 1.0, speed = 1.0

    private var fontSize: CGFloat = 17
    private var laneHeight: CGFloat = 26
    private var topInset: CGFloat = 8
    private var travel: Double = 9

    private var link: CADisplayLink?
    private var active: [Int: UILabel] = [:]
    private var pool: [UILabel] = []
    private var lastSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply(fontScale: Double, opacity: Double, density: Double, speed: Double) {
        let changed = fontScale != self.fontScale || density != self.density || speed != self.speed
        self.fontScale = fontScale; self.opacity = opacity; self.density = density; self.speed = speed
        for label in active.values { label.alpha = CGFloat(opacity) }
        for label in pool { label.alpha = CGFloat(opacity) }
        if changed { rebuild() }
    }

    func setComments(_ comments: [DanmakuComment]) {
        guard comments.count != self.comments.count
            || comments.first?.id != self.comments.first?.id
            || comments.last?.id != self.comments.last?.id else { return }
        self.comments = comments
        rebuild()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { start() } else { stop() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastSize {
            lastSize = bounds.size
            rebuild()
        }
    }

    private func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    private func recycleAll() {
        for (_, label) in active { label.removeFromSuperview(); pool.append(label) }
        active.removeAll(keepingCapacity: true)
    }

    private func rebuild() {
        recycleAll()
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { placed = []; return }
        fontSize = max(11, 17 * CGFloat(fontScale))
        laneHeight = fontSize * 1.5
        topInset = max(8, size.height * 0.04)
        travel = 9.0 / max(0.4, min(2.5, speed))
        let usableHeight = size.height * 0.56
        let maxLanes = max(1, Int(usableHeight / laneHeight))
        let activeLanes = max(1, min(maxLanes, Int((Double(maxLanes) * max(0.2, min(1, density))).rounded())))
        let gap = fontSize
        var freeAt = [Double](repeating: -.greatestFiniteMagnitude, count: activeLanes)
        var result: [Placed] = []
        result.reserveCapacity(comments.count)
        for comment in comments {
            let spawn = Double(comment.offsetMs) / 1000
            let width = estimatedWidth(comment.text)
            var chosen = -1
            for lane in 0..<activeLanes where freeAt[lane] <= spawn { chosen = lane; break }
            guard chosen >= 0 else { continue }
            freeAt[chosen] = spawn + travel * Double((width + gap) / (size.width + width))
            result.append(Placed(lane: chosen, spawn: spawn, estimatedWidth: width, text: comment.text))
        }
        placed = result   // already ordered by spawn: comments arrive sorted by offset
    }

    private func estimatedWidth(_ text: String) -> CGFloat {
        var units: CGFloat = 0
        for scalar in text.unicodeScalars { units += scalar.value > 0x2E7F ? 1.0 : 0.55 }
        return max(fontSize, units * fontSize)
    }

    private func dequeueLabel() -> UILabel {
        let label = pool.popLast() ?? makeLabel()
        label.alpha = CGFloat(opacity)
        addSubview(label)
        return label
    }

    private func makeLabel() -> UILabel {
        let label = UILabel()
        label.textColor = .white
        label.numberOfLines = 1
        label.layer.shadowColor = UIColor.black.cgColor
        label.layer.shadowRadius = 1.5
        label.layer.shadowOpacity = 0.85
        label.layer.shadowOffset = CGSize(width: 0, height: 0.5)
        return label
    }

    // Binary search: first index whose bullet is still alive at t (spawn >= t - travel).
    private func lowerBound(spawnAtLeast value: Double) -> Int {
        var lo = 0, hi = placed.count
        while lo < hi { let mid = (lo + hi) / 2; if placed[mid].spawn < value { lo = mid + 1 } else { hi = mid } }
        return lo
    }

    @objc private func tick() {
        guard let player, bounds.width > 1, !placed.isEmpty else { return }
        let t = player.currentTime().seconds
        guard t.isFinite else { return }
        let first = lowerBound(spawnAtLeast: t - travel)
        let last = lowerBound(spawnAtLeast: t + 0.0001)   // spawn <= t
        let width = bounds.width

        for key in active.keys where key < first || key >= last {
            if let label = active.removeValue(forKey: key) { label.removeFromSuperview(); pool.append(label) }
        }
        guard first < last else { return }
        for i in first..<last {
            let item = placed[i]
            let dt = t - item.spawn
            let progress = dt / travel
            let label: UILabel
            if let existing = active[i] {
                label = existing
            } else {
                label = dequeueLabel()
                label.font = .systemFont(ofSize: fontSize, weight: .medium)
                label.text = item.text
                label.sizeToFit()
                active[i] = label
            }
            let x = width - CGFloat(progress) * (width + label.bounds.width)
            label.frame.origin = CGPoint(x: x, y: topInset + CGFloat(item.lane) * laneHeight)
        }
    }
}
