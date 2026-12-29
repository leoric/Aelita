import AppKit
import Combine
import SwiftUI

private struct NativeProgressConfiguration {
    let accent: NSColor
    let neutral: NSColor
    let scale: CGFloat
    let compactStreamIndicator: Bool
    let isStream: Bool
    let isBuffering: Bool
    let isPlaying: Bool
    let duration: Double
    let trim: TrackTrim
    /// A local track is playing, so the position moves on between samples.
    let isAdvancing: Bool
    let isStalled: Bool
    let rate: Double
}

/// The native bar, plus the trim tooltips. Those are SwiftUI `.help` areas laid over it,
/// as tooltips set on the native view don't appear.
struct PlayerProgressBar: View {
    let accent: Color
    var neutral: Color = .secondary
    var scale: CGFloat = 1
    var compactStreamIndicator = false

    static let trackWidth: CGFloat = 400
    static let sideSlotWidth: CGFloat = 80
    static let preferredWidth: CGFloat = trackWidth + 2 * (sideSlotWidth + 8)

    @EnvironmentObject private var playbackManager: PlaybackManager

    var body: some View {
        NativeProgressRepresentable(
            accent: accent,
            neutral: neutral,
            scale: scale,
            compactStreamIndicator: compactStreamIndicator
        )
        .overlay { trimHelp }
    }

    /// Hover areas over the locked parts of the bar and over the duration.
    @ViewBuilder private var trimHelp: some View {
        let trim = playbackManager.currentTrim
        let duration = HelperUtils.sanitizedDuration(playbackManager.currentTrack?.duration ?? 0)
        if !playbackManager.hasStation, !trim.isEmpty, duration > 0 {
            GeometryReader { geometry in
                // The same geometry as `NativePlayerProgressView.trackFrame`.
                let side = compactStreamIndicator ? 50 * scale : Self.sideSlotWidth
                let trackX = side + 8 * scale
                let trackWidth = max(0, geometry.size.width - 2 * trackX)
                let start = min(trim.start ?? 0, duration)
                let end = max(start, min(trim.end ?? duration, duration))
                let startWidth = trackWidth * CGFloat(start / duration)
                let endWidth = trackWidth * CGFloat((duration - end) / duration)
                let summary = trim.summary(of: duration)

                ZStack(alignment: .topLeading) {
                    helpArea(summary, x: trackX, width: startWidth, height: geometry.size.height)
                    helpArea(
                        summary, x: trackX + trackWidth - endWidth,
                        width: endWidth, height: geometry.size.height
                    )
                    helpArea(summary, x: geometry.size.width - side, width: side, height: geometry.size.height)
                }
            }
        }
    }

    @ViewBuilder
    private func helpArea(_ text: String, x: CGFloat, width: CGFloat, height: CGFloat) -> some View {
        if width > 0 {
            Color.clear
                .frame(width: width, height: height)
                .contentShape(Rectangle())
                .help(text)
                .offset(x: x)
        }
    }
}

/// Keeps periodic progress changes out of SwiftUI's layout graph. The native
/// view updates its labels and layers directly from `PlaybackProgressState`.
private struct NativeProgressRepresentable: NSViewRepresentable {
    let accent: Color
    var neutral: Color = .secondary
    var scale: CGFloat = 1
    var compactStreamIndicator = false

    @EnvironmentObject private var playbackManager: PlaybackManager

    func makeNSView(context: Context) -> NativePlayerProgressView {
        NativePlayerProgressView(playbackManager: playbackManager)
    }

    func updateNSView(_ view: NativePlayerProgressView, context: Context) {
        let streamIsBuffering = playbackManager.radioConnectionPhase == .connecting ||
            playbackManager.radioConnectionPhase == .reconnecting
        let streamIsLive = playbackManager.radioConnectionPhase == .playing
        view.configure(NativeProgressConfiguration(
            accent: NSColor(accent),
            neutral: NSColor(neutral),
            scale: scale,
            compactStreamIndicator: compactStreamIndicator,
            isStream: playbackManager.hasStation,
            isBuffering: streamIsBuffering,
            isPlaying: streamIsLive,
            duration: playbackManager.currentTrack?.duration ?? 0,
            trim: playbackManager.hasStation ? TrackTrim() : playbackManager.currentTrim,
            isAdvancing: !playbackManager.hasStation && playbackManager.isPlaying
                && !playbackManager.isBuffering,
            isStalled: playbackManager.isBuffering,
            rate: Double(playbackManager.playbackRate)
        ))
    }
}

final class NativePlayerProgressView: NSView {
    private weak var playbackManager: PlaybackManager?
    private var progressSubscription: AnyCancellable?
    private var displayOptionsSubscription: AnyCancellable?
    private var trackingArea: NSTrackingArea?

    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let trailingLabel = NSTextField(labelWithString: "0:00")
    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private let bufferingLayer = CALayer()
    private let liveDotLayer = CALayer()
    private let thumbLayer = CALayer()
    private let leadingTrimLayer = CALayer()
    private let trailingTrimLayer = CALayer()

    private var accent = NSColor.controlAccentColor
    private var neutral = NSColor.secondaryLabelColor
    private var scale: CGFloat = 1
    private var compactStreamIndicator = false
    private var duration: Double = 0
    private var trim = TrackTrim()
    /// The last sampled position, and when it arrived.
    private var currentTime: Double = 0
    private var sampledAt = CACurrentMediaTime()
    private var isAdvancing = false
    private var isStalled = false
    private var rate: Double = 1
    private var isStream = false
    private var isBuffering = false
    private var isPlaying = false
    private var isDragging = false
    private var isHovering = false
    private var trackID: UUID?
    private var animatedTrackFrame = CGRect.zero

    // MARK: - Lifecycle

    init(playbackManager: PlaybackManager) {
        self.playbackManager = playbackManager
        super.init(frame: .zero)
        setup()
        progressSubscription = playbackManager.playbackProgressState.$currentTime
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] time in
                guard let self, !self.isDragging else { return }
                self.take(sample: time)
                self.redraw(animated: true)
            }
        displayOptionsSubscription = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateStreamAnimations(bufferWidth: max(24, self.trackFrame.width * 0.3))
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 14 * scale)
    }

    // MARK: - Configuration

    fileprivate func configure(_ configuration: NativeProgressConfiguration) {
        let nextTrackID = playbackManager?.currentTrack?.id
        let sample = playbackManager?.playbackProgressState.currentTime ?? 0
        if nextTrackID != trackID {
            take(sample: sample)
        } else if rate != configuration.rate || isStalled != configuration.isStalled {
            // Neither publishes a position, so carry on from where the fill is.
            take(sample: displayedTime)
        } else if isAdvancing != configuration.isAdvancing {
            take(sample: sample)
        }
        isAdvancing = configuration.isAdvancing
        isStalled = configuration.isStalled
        rate = configuration.rate
        if nextTrackID != trackID {
            trackID = nextTrackID
            isDragging = false
        }
        accent = configuration.accent
        neutral = configuration.neutral
        if scale != configuration.scale {
            scale = configuration.scale
            invalidateIntrinsicContentSize()
        }
        compactStreamIndicator = configuration.compactStreamIndicator
        isStream = configuration.isStream
        isBuffering = configuration.isBuffering
        isPlaying = configuration.isPlaying
        duration = configuration.duration
        trim = configuration.trim
        updateLabelStyle()
        updateColors()
        updateLabels()
        redraw(animated: false)
    }

    private func setup() {
        wantsLayer = true
        layer?.masksToBounds = false

        for label in [elapsedLabel, trailingLabel] {
            label.alignment = label === elapsedLabel ? .right : .left
            addSubview(label)
        }
        updateLabelStyle()

        layer?.addSublayer(trackLayer)
        // Inside the track, so its rounded ends clip them and the fill draws above.
        trackLayer.masksToBounds = true
        trackLayer.addSublayer(leadingTrimLayer)
        trackLayer.addSublayer(trailingTrimLayer)
        layer?.addSublayer(fillLayer)
        layer?.addSublayer(bufferingLayer)
        layer?.addSublayer(liveDotLayer)
        layer?.addSublayer(thumbLayer)
        updateColors()
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        let sideWidth = sideSlotWidth
        elapsedLabel.frame = NSRect(x: 0, y: 0, width: sideWidth, height: bounds.height)
        trailingLabel.frame = NSRect(x: bounds.width - sideWidth, y: 0, width: sideWidth, height: bounds.height)
        redraw(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: trackFrame.insetBy(dx: -4, dy: -3),
            options: [.activeInKeyWindow, .mouseEnteredAndExited],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - Interaction

    override func mouseEntered(with event: NSEvent) {
        guard !isStream, duration > 0 else { return }
        isHovering = true
        updateThumbVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        updateThumbVisibility()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard !isStream, duration > 0, trackFrame.insetBy(dx: -4, dy: -3).contains(point),
              !isTrimmedAway(at: point.x) else { return }
        isDragging = true
        updateProgress(at: point.x)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        updateProgress(at: convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        updateProgress(at: convert(event.locationInWindow, from: nil).x)
        isDragging = false
        take(sample: currentTime)
        redraw(animated: false)
        playbackManager?.seekTo(time: currentTime)
    }

    // MARK: - Progress

    private var trackFrame: CGRect {
        let sideWidth = sideSlotWidth
        let spacing = 8 * scale
        let trackHeight = 4 * scale
        return CGRect(
            x: sideWidth + spacing,
            y: (bounds.height - trackHeight) / 2,
            width: max(0, bounds.width - 2 * (sideWidth + spacing)),
            height: trackHeight
        )
    }

    private var sideSlotWidth: CGFloat {
        compactStreamIndicator ? 50 * scale : PlayerProgressBar.sideSlotWidth
    }

    private var thumbSize: CGFloat {
        compactStreamIndicator ? 10 * scale : 12
    }

    /// The part of the timeline that plays, in seconds.
    private var playable: ClosedRange<Double> {
        let length = HelperUtils.sanitizedDuration(duration)
        let start = min(trim.start ?? 0, length)
        return start...max(start, min(trim.end ?? length, length))
    }

    private func isTrimmedAway(at x: CGFloat) -> Bool {
        let frame = trackFrame
        guard !trim.isEmpty, frame.width > 0 else { return false }
        let time = Double((x - frame.minX) / frame.width) * duration
        // The very ends of the bar stay clickable on an untrimmed side.
        return (trim.start != nil && time < playable.lowerBound) ||
            (trim.end != nil && time > playable.upperBound)
    }

    /// Keeps a drag inside the playable part. Landing on the stop time itself would count
    /// as going past it, so stay just short.
    private func seekable(_ time: Double) -> Double {
        let range = playable
        let upper = trim.end == nil ? range.upperBound : max(range.lowerBound, range.upperBound - 0.1)
        return min(upper, max(range.lowerBound, time))
    }

    private func updateProgress(at x: CGFloat) {
        let frame = trackFrame
        guard frame.width > 0 else { return }
        let fraction = min(1, max(0, (x - frame.minX) / frame.width))
        take(sample: seekable(fraction * HelperUtils.sanitizedDuration(duration)))
        redraw(animated: false)
    }

    private func take(sample time: Double) {
        currentTime = HelperUtils.sanitizedDuration(time)
        sampledAt = CACurrentMediaTime()
    }

    private var isGliding: Bool {
        isAdvancing && !isDragging && !isStream && duration > 0
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Where the fill is now: the last sample, moved on by the time since it arrived.
    private var displayedTime: Double {
        guard isGliding else { return currentTime }
        let elapsed = CACurrentMediaTime() - sampledAt
        return max(currentTime, min(currentTime + elapsed * rate, playable.upperBound))
    }

    private func redraw(animated: Bool) {
        updateLabels()

        let frame = trackFrame
        let shownTime = displayedTime
        let fraction = duration > 0 ? min(1, max(0, shownTime / duration)) : 0
        // Where the trimmed parts begin and end along the bar.
        let startX: CGFloat = duration > 0 ? frame.width * playable.lowerBound / duration : 0
        let endX: CGFloat = duration > 0 ? frame.width * playable.upperBound / duration : frame.width
        let fillWidth: CGFloat = isStream
            ? (isPlaying && !isBuffering ? frame.width : 0)
            : max(0, frame.width * fraction - startX)
        let bufferWidth = max(24, frame.width * 0.3)
        let dotSize = 6 * scale
        let thumbSize = thumbSize

        CATransaction.begin()
        // While playing, `glide` does the animating.
        CATransaction.setAnimationDuration(animated && !isGliding ? 0.2 : 0)
        trackLayer.frame = frame
        fillLayer.frame = CGRect(x: frame.minX + startX, y: frame.minY, width: fillWidth, height: frame.height)
        leadingTrimLayer.frame = CGRect(x: 0, y: 0, width: startX, height: frame.height)
        trailingTrimLayer.frame = CGRect(x: endX, y: 0, width: max(0, frame.width - endX), height: frame.height)
        bufferingLayer.bounds = CGRect(x: 0, y: 0, width: bufferWidth, height: frame.height)
        bufferingLayer.position = CGPoint(x: frame.minX + bufferWidth / 2, y: frame.midY)
        bufferingLayer.zPosition = 1
        liveDotLayer.frame = CGRect(
            x: bounds.width - sideSlotWidth,
            y: (bounds.height - dotSize) / 2,
            width: dotSize,
            height: dotSize
        )
        liveDotLayer.zPosition = 1
        thumbLayer.frame = CGRect(
            x: frame.minX + frame.width * fraction - thumbSize / 2,
            y: (bounds.height - thumbSize) / 2,
            width: thumbSize,
            height: thumbSize
        )
        trackLayer.cornerRadius = frame.height / 2
        fillLayer.cornerRadius = frame.height / 2
        bufferingLayer.cornerRadius = frame.height / 2
        liveDotLayer.cornerRadius = dotSize / 2
        thumbLayer.cornerRadius = thumbSize / 2
        glide(from: shownTime, trackFrame: frame)
        CATransaction.commit()
        updateStreamAnimations(bufferWidth: bufferWidth)
        updateThumbVisibility()
    }

    /// Lets Core Animation move the fill and thumb at playing speed to the end of the
    /// playable part. Pause, seek, speed and track changes and each sample replace it.
    private func glide(from time: Double, trackFrame frame: CGRect) {
        for layer in [fillLayer, thumbLayer] {
            layer.removeAnimation(forKey: "glidePosition")
            layer.removeAnimation(forKey: "glideWidth")
        }
        guard isGliding, rate > 0, frame.width > 0 else { return }

        let target = playable.upperBound
        guard target > time else { return }

        let distance = frame.width * (target - time) / duration
        let seconds = (target - time) / rate
        // About one step per pixel: a long track needs far fewer frames than a short one.
        let pixelsPerSecond = frame.width * (window?.backingScaleFactor ?? 2) * rate / duration
        let frameRate = Float(min(60, max(10, pixelsPerSecond)))

        func move(_ layer: CALayer, _ keyPath: String, key: String, from: CGFloat, by delta: CGFloat) {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = from
            animation.toValue = from + delta
            animation.duration = seconds
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            animation.preferredFrameRateRange = CAFrameRateRange(
                minimum: 8, maximum: frameRate, preferred: frameRate
            )
            layer.setValue(from + delta, forKeyPath: keyPath)
            layer.add(animation, forKey: key)
        }

        // The fill grows to the right from a fixed left edge: its centre moves half as far.
        move(fillLayer, "position.x", key: "glidePosition", from: fillLayer.position.x, by: distance / 2)
        move(fillLayer, "bounds.size.width", key: "glideWidth", from: fillLayer.bounds.width, by: distance)
        move(thumbLayer, "position.x", key: "glidePosition", from: thumbLayer.position.x, by: distance)
    }

    // MARK: - Appearance

    private func updateLabels() {
        // Both labels count within the playable part.
        elapsedLabel.stringValue = HelperUtils.formattedDuration(max(0, currentTime - playable.lowerBound))
        if isStream {
            if compactStreamIndicator {
                trailingLabel.stringValue = ""
            } else {
                trailingLabel.stringValue = isBuffering
                    ? String(localized: "CONNECTING")
                    : (isPlaying ? String(localized: "LIVE") : "")
            }
            trailingLabel.frame.origin.x = bounds.width - sideSlotWidth + (isPlaying ? 10 * scale : 0)
        } else {
            trailingLabel.stringValue = HelperUtils.formattedDuration(playable.upperBound - playable.lowerBound)
            trailingLabel.frame.origin.x = bounds.width - sideSlotWidth
        }
    }

    private func updateLabelStyle() {
        let fontSize = (compactStreamIndicator ? 10 : 11) * scale
        for label in [elapsedLabel, trailingLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
            label.textColor = neutral.withAlphaComponent(0.8)
        }
        if !trim.isEmpty, let font = trailingLabel.font {
            trailingLabel.font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
    }

    private func updateColors() {
        // `cgColor` freezes a dynamic color against the current drawing appearance, which
        // outside of drawing callbacks isn't necessarily the one this view is shown in.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trackLayer.backgroundColor = neutral.withAlphaComponent(compactStreamIndicator ? 0.3 : 0.2).cgColor
            fillLayer.backgroundColor = accent.withAlphaComponent(isStream ? 0.45 : 1).cgColor
            bufferingLayer.backgroundColor = accent.withAlphaComponent(0.6).cgColor
            liveDotLayer.backgroundColor = NSColor.systemRed.cgColor
            thumbLayer.backgroundColor = accent.cgColor
            leadingTrimLayer.backgroundColor = NSColor.systemGray.withAlphaComponent(0.6).cgColor
            trailingTrimLayer.backgroundColor = leadingTrimLayer.backgroundColor
            CATransaction.commit()
        }
    }

    private func updateThumbVisibility() {
        thumbLayer.isHidden = isStream || duration <= 0 || (!isDragging && !isHovering)
    }

    private func updateStreamAnimations(bufferWidth: CGFloat) {
        bufferingLayer.isHidden = !isStream || !isBuffering
        liveDotLayer.isHidden = !isStream || (!isPlaying && (!isBuffering || !compactStreamIndicator))
        effectiveAppearance.performAsCurrentDrawingAppearance {
            liveDotLayer.backgroundColor = (isBuffering ? accent : NSColor.systemRed).cgColor
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if bufferingLayer.isHidden || reduceMotion {
            bufferingLayer.removeAnimation(forKey: "sweep")
        } else if bufferingLayer.animation(forKey: "sweep") == nil || animatedTrackFrame != trackFrame {
            let frame = trackFrame
            let sweep = CABasicAnimation(keyPath: "position.x")
            sweep.fromValue = frame.minX + bufferWidth / 2
            sweep.toValue = frame.maxX - bufferWidth / 2
            sweep.duration = 1.1
            sweep.autoreverses = true
            sweep.repeatCount = .infinity
            sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bufferingLayer.add(sweep, forKey: "sweep")
        }
        animatedTrackFrame = trackFrame

        if liveDotLayer.isHidden || reduceMotion {
            liveDotLayer.removeAnimation(forKey: "pulse")
            liveDotLayer.opacity = 1
        } else if liveDotLayer.animation(forKey: "pulse") == nil {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = isBuffering ? 0.2 : 0.3
            pulse.duration = 0.45
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            liveDotLayer.add(pulse, forKey: "pulse")
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    // MARK: - Accessibility

    override func isAccessibilityElement() -> Bool { !isStream && duration > 0 }
    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func accessibilityLabel() -> String? { String(localized: "Playback position") }
    override func accessibilityMinValue() -> Any? { 0 }
    override func accessibilityMaxValue() -> Any? { duration }
    override func accessibilityValue() -> Any? { currentTime }

    func accessibilitySetValue(_ value: Any?) {
        guard let value = value as? NSNumber else { return }
        seekFromAccessibility(to: value.doubleValue)
    }

    override func accessibilityPerformIncrement() -> Bool {
        seekFromAccessibility(to: currentTime + 5)
    }

    override func accessibilityPerformDecrement() -> Bool {
        seekFromAccessibility(to: currentTime - 5)
    }

    @discardableResult
    private func seekFromAccessibility(to time: Double) -> Bool {
        guard !isStream, duration > 0 else { return false }
        take(sample: seekable(time))
        redraw(animated: false)
        playbackManager?.seekTo(time: currentTime)
        return true
    }
}
