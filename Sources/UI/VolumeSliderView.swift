import AppKit
import MySoundCore
import SwiftUI

/// Custom horizontal gain slider supporting `0%...maxGain` (up to `200%`),
/// explicit `100%` unity divider + amber boost zone when boost is supported,
/// trackpad scroll, and double-click reset.
struct VolumeSliderView: View {
    let value: Float
    let maxGain: Float
    let isMuted: Bool
    let accessibilityLabel: String
    let onChange: (Float) -> Void

    @State private var scrollBaseValue: Float
    @State private var lastInteractionAt: Date = .distantPast

    private let trackHeight: CGFloat = 5
    private let thumbDiameter: CGFloat = 13
    private let detentRange: ClosedRange<Float> = 0.97...1.03

    init(
        value: Float,
        maxGain: Float = GainLimits.max,
        isMuted: Bool,
        accessibilityLabel: String = "Volumen",
        onChange: @escaping (Float) -> Void
    ) {
        let boundedMax = max(0.01, min(GainLimits.max, maxGain))
        self.value = value
        self.maxGain = boundedMax
        self.isMuted = isMuted
        self.accessibilityLabel = accessibilityLabel
        self.onChange = onChange
        self._scrollBaseValue = State(initialValue: min(boundedMax, GainLimits.clamp(value)))
    }

    private func clampToMax(_ raw: Float) -> Float {
        min(maxGain, GainLimits.clamp(raw))
    }

    var body: some View {
        let clampedValue = clampToMax(value)
        let hasBoostRange = maxGain > GainLimits.unity + 0.001

        GeometryReader { geometry in
            let width = max(thumbDiameter + 2, geometry.size.width)
            let halfThumb = thumbDiameter / 2
            let usableWidth = max(1, width - thumbDiameter)
            let normalized = CGFloat(clampedValue / maxGain)
            let thumbCenterX = halfThumb + normalized * usableWidth

            let unityFraction = CGFloat(min(1, GainLimits.unity / maxGain))
            let unityX = halfThumb + unityFraction * usableWidth

            let baseFillWidth: CGFloat = {
                guard clampedValue > 0.0001 else { return 0 }
                return hasBoostRange ? min(thumbCenterX, unityX) : thumbCenterX
            }()
            let boostFillWidth: CGFloat = {
                guard hasBoostRange, clampedValue > GainLimits.unity else { return 0 }
                return max(0, thumbCenterX - unityX)
            }()

            ZStack(alignment: .leading) {
                // Track + subtle boost zone tint + 0–100% fill + 100–200% boost fill
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.white.opacity(0.14))

                    if hasBoostRange {
                        Rectangle()
                            .fill(Color.orange.opacity(isMuted ? 0.06 : 0.16))
                            .frame(width: max(0, width - unityX))
                            .offset(x: unityX)
                    }

                    Rectangle()
                        .fill(
                            isMuted
                                ? AnyShapeStyle(Color.secondary.opacity(0.35))
                                : AnyShapeStyle(
                                    LinearGradient(
                                        colors: [
                                            Color(red: 0.22, green: 0.72, blue: 1.0),
                                            Color.accentColor
                                        ],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                        )
                        .frame(width: baseFillWidth)

                    if boostFillWidth > 0 {
                        Rectangle()
                            .fill(
                                isMuted
                                    ? AnyShapeStyle(Color.secondary.opacity(0.35))
                                    : AnyShapeStyle(
                                        LinearGradient(
                                            colors: [
                                                Color.orange,
                                                Color(red: 1.0, green: 0.34, blue: 0.24)
                                            ],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                            )
                            .frame(width: boostFillWidth)
                            .offset(x: unityX)
                    }
                }
                .frame(width: width, height: trackHeight)
                .clipShape(Capsule())
                .position(x: width / 2, y: geometry.size.height / 2)

                // Prominent 100% unity divider tick extending above/below track
                if hasBoostRange {
                    Capsule()
                        .fill(Color.white.opacity(isMuted ? 0.25 : 0.70))
                        .frame(width: 1.5, height: 14)
                        .position(x: unityX, y: geometry.size.height / 2)
                }

                // Draggable thumb
                Circle()
                    .fill(isMuted ? Color(nsColor: .systemGray) : Color.white)
                    .overlay {
                        Circle()
                            .strokeBorder(Color.black.opacity(0.22), lineWidth: 0.5)
                    }
                    .shadow(color: .black.opacity(0.28), radius: 1.5, y: 0.75)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .position(x: thumbCenterX, y: geometry.size.height / 2)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let fraction = Float((gesture.location.x - halfThumb) / usableWidth)
                        var gain = clampToMax(fraction * maxGain)
                        if hasBoostRange, detentRange.contains(gain) {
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
                        let target = clampToMax(GainLimits.unity)
                        lastInteractionAt = Date()
                        scrollBaseValue = target
                        onChange(target)
                    }
            )
            .overlay {
                ScrollWheelCaptureView { delta in
                    lastInteractionAt = Date()
                    let next = clampToMax(scrollBaseValue + delta)
                    scrollBaseValue = next
                    onChange(next)
                }
            }
        }
        .frame(height: 22)
        .pointingHandCursor()
        .onChange(of: value) { _, newValue in
            if Date().timeIntervalSince(lastInteractionAt) > 0.35 {
                scrollBaseValue = clampToMax(newValue)
            }
        }
        .onChange(of: maxGain) { _, newMax in
            scrollBaseValue = min(newMax, GainLimits.clamp(value))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isMuted ? "Silenciado" : "\(Int((clampedValue * 100).rounded())) por ciento")
        .accessibilityAdjustableAction { direction in
            let step: Float = 0.05
            switch direction {
            case .increment:
                onChange(clampToMax(clampedValue + step))
            case .decrement:
                onChange(clampToMax(clampedValue - step))
            @unknown default:
                break
            }
        }
    }
}
