import AppKit
import MySoundCore
import SwiftUI

/// Custom horizontal gain slider supporting 0%...200% range (`0.0...2.0`),
/// unity detent at 100%, orange boost segment above 100%, trackpad scroll, and double-click reset.
struct VolumeSliderView: View {
    let value: Float
    let isMuted: Bool
    let accessibilityLabel: String
    let onChange: (Float) -> Void

    @State private var scrollBaseValue: Float
    @State private var lastInteractionAt: Date = .distantPast

    private let trackHeight: CGFloat = 6
    private let thumbDiameter: CGFloat = 14
    private let detentRange: ClosedRange<Float> = 0.97...1.03

    init(
        value: Float,
        isMuted: Bool,
        accessibilityLabel: String = "Volumen",
        onChange: @escaping (Float) -> Void
    ) {
        self.value = value
        self.isMuted = isMuted
        self.accessibilityLabel = accessibilityLabel
        self.onChange = onChange
        self._scrollBaseValue = State(initialValue: GainLimits.clamp(value))
    }

    var body: some View {
        let clampedValue = GainLimits.clamp(value)

        GeometryReader { geometry in
            let width = max(thumbDiameter + 2, geometry.size.width)
            let halfThumb = thumbDiameter / 2
            let usableWidth = max(1, width - thumbDiameter)
            let normalized = CGFloat(clampedValue / GainLimits.max)
            let thumbCenterX = halfThumb + normalized * usableWidth
            let unityX = width * 0.5
            let baseFillWidth = clampedValue <= 0.0001 ? 0 : min(thumbCenterX, unityX)
            let boostFillWidth = clampedValue > GainLimits.unity ? max(0, thumbCenterX - unityX) : 0

            ZStack(alignment: .leading) {
                // Unity (100%) tick mark behind the track
                Capsule()
                    .fill(Color.primary.opacity(isMuted ? 0.2 : 0.38))
                    .frame(width: 1.5, height: 12)
                    .position(x: unityX, y: geometry.size.height / 2)

                // Track + 0–100% accent fill + 100–200% boost fill
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.14))

                    Rectangle()
                        .fill(isMuted ? Color.secondary.opacity(0.35) : Color.accentColor)
                        .frame(width: baseFillWidth)

                    if boostFillWidth > 0 {
                        Rectangle()
                            .fill(isMuted ? Color.secondary.opacity(0.35) : Color.orange)
                            .frame(width: boostFillWidth)
                            .offset(x: unityX)
                    }
                }
                .frame(width: width, height: trackHeight)
                .clipShape(Capsule())
                .position(x: width / 2, y: geometry.size.height / 2)

                // Draggable thumb
                Circle()
                    .fill(isMuted ? Color(nsColor: .systemGray) : Color.white)
                    .overlay {
                        Circle()
                            .strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5)
                    }
                    .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.75)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .position(x: thumbCenterX, y: geometry.size.height / 2)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let fraction = Float((gesture.location.x - halfThumb) / usableWidth)
                        var gain = GainLimits.clamp(fraction * GainLimits.max)
                        if detentRange.contains(gain) {
                            gain = GainLimits.unity
                        }
                        lastInteractionAt = Date()
                        scrollBaseValue = gain
                        onChange(gain)
                    }
            )
            .simultaneousGesture(
                TapGesture(count: 2)
                    .onEnded {
                        lastInteractionAt = Date()
                        scrollBaseValue = GainLimits.unity
                        onChange(GainLimits.unity)
                    }
            )
            .overlay {
                ScrollWheelCaptureView { delta in
                    lastInteractionAt = Date()
                    let next = GainLimits.clamp(scrollBaseValue + delta)
                    scrollBaseValue = next
                    onChange(next)
                }
            }
        }
        .frame(height: 22)
        .pointingHandCursor()
        .onChange(of: value) { _, newValue in
            if Date().timeIntervalSince(lastInteractionAt) > 0.35 {
                scrollBaseValue = GainLimits.clamp(newValue)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isMuted ? "Silenciado" : "\(Int((clampedValue * 100).rounded())) por ciento")
        .accessibilityAdjustableAction { direction in
            let step: Float = 0.05
            switch direction {
            case .increment:
                onChange(GainLimits.clamp(clampedValue + step))
            case .decrement:
                onChange(GainLimits.clamp(clampedValue - step))
            @unknown default:
                break
            }
        }
    }
}
