import AppKit
import MySoundCore
import SwiftUI

/// Native AppKit behind-window blur backing for Apple Liquid Glass surfaces.
public struct LiquidGlassBackdrop: NSViewRepresentable {
    public let material: NSVisualEffectView.Material
    public let blendingMode: NSVisualEffectView.BlendingMode
    public let isEmphasized: Bool

    public init(
        material: NSVisualEffectView.Material = .hudWindow,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
        isEmphasized: Bool = true
    ) {
        self.material = material
        self.blendingMode = blendingMode
        self.isEmphasized = isEmphasized
    }

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = isEmphasized
        return view
    }

    public func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = .active
        nsView.isEmphasized = isEmphasized
    }
}

/// Multi-layer translucent Liquid Glass shell with behind-window vibrancy, cool dark glaze,
/// subtle top luminance sheen, and specular edge border.
public struct LiquidGlassSurface<S: InsettableShape>: View {
    private let shape: S
    private let material: NSVisualEffectView.Material
    private let tintOpacity: Double
    private let borderOpacity: Double

    public init(
        shape: S,
        material: NSVisualEffectView.Material = .hudWindow,
        tintOpacity: Double = 0.42,
        borderOpacity: Double = 1.0
    ) {
        self.shape = shape
        self.material = material
        self.tintOpacity = tintOpacity
        self.borderOpacity = borderOpacity
    }

    public var body: some View {
        ZStack {
            LiquidGlassBackdrop(material: material, blendingMode: .behindWindow, isEmphasized: true)

            LinearGradient(
                colors: [
                    Color.black.opacity(tintOpacity * 0.72),
                    Color(red: 0.04, green: 0.06, blue: 0.11).opacity(tintOpacity)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            LinearGradient(
                colors: [
                    Color.white.opacity(0.14),
                    Color.white.opacity(0.03),
                    Color.clear
                ],
                startPoint: .top,
                endPoint: .center
            )
            .allowsHitTesting(false)
        }
        .clipShape(shape)
        .overlay {
            shape
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.34 * borderOpacity),
                            Color.white.opacity(0.10 * borderOpacity),
                            Color.white.opacity(0.18 * borderOpacity)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.0
                )
        }
    }
}

/// Transparent cursor-tracking helper view that applies `NSCursor.pointingHand` cleanly even inside
/// non-activating panels and resets to `.arrow` when removed.
private final class PointingCursorNSView: NSView {
    private static var activeHoverCount = 0

    var isCursorEnabled = true {
        didSet {
            if oldValue != isCursorEnabled {
                updateCursorNow()
                window?.invalidateCursorRects(for: self)
            }
        }
    }

    private var trackingArea: NSTrackingArea?
    private var isInside = false
    private var countedHover = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        if isCursorEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        if isCursorEnabled {
            NSCursor.pointingHand.set()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isInside = true
        if !countedHover {
            countedHover = true
            Self.activeHoverCount += 1
        }
        updateCursorNow()
    }

    override func mouseExited(with event: NSEvent) {
        isInside = false
        releaseHoverAndResetCursorIfIdle()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            isInside = false
            releaseHoverAndResetCursorIfIdle()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    private func releaseHoverAndResetCursorIfIdle() {
        guard countedHover else { return }
        countedHover = false
        Self.activeHoverCount = max(0, Self.activeHoverCount - 1)
        DispatchQueue.main.async {
            if Self.activeHoverCount == 0 {
                NSCursor.arrow.set()
            }
        }
    }

    private func updateCursorNow() {
        guard isInside else { return }
        if isCursorEnabled {
            NSCursor.pointingHand.set()
        } else {
            releaseHoverAndResetCursorIfIdle()
        }
    }
}

private struct PointingCursorOverlay: NSViewRepresentable {
    let enabled: Bool

    func makeNSView(context: Context) -> PointingCursorNSView {
        let view = PointingCursorNSView()
        view.isCursorEnabled = enabled
        return view
    }

    func updateNSView(_ nsView: PointingCursorNSView, context: Context) {
        nsView.isCursorEnabled = enabled
    }
}

public extension View {
    /// Displays the pointing-hand cursor over interactive elements without leaking cursor state.
    func pointingHandCursor(enabled: Bool = true) -> some View {
        background(PointingCursorOverlay(enabled: enabled).allowsHitTesting(false))
    }
}

/// Interactive circular/rounded glass icon button with spring hover/press feedback and pointing-hand cursor.
public struct GlassIconButtonStyle: ButtonStyle {
    private let size: CGFloat?
    private let cornerRadius: CGFloat
    private let activeTint: Color?

    public init(size: CGFloat? = nil, cornerRadius: CGFloat = 8, activeTint: Color? = nil) {
        self.size = size
        self.cornerRadius = cornerRadius
        self.activeTint = activeTint
    }

    public func makeBody(configuration: Configuration) -> some View {
        GlassIconButtonBody(
            configuration: configuration,
            size: size,
            cornerRadius: cornerRadius,
            activeTint: activeTint
        )
    }
}

private struct GlassIconButtonBody: View {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    let configuration: ButtonStyle.Configuration
    let size: CGFloat?
    let cornerRadius: CGFloat
    let activeTint: Color?

    var body: some View {
        configuration.label
            .frame(width: size, height: size)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(backgroundColor)
                    .overlay {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(
                                Color.white.opacity(isHovered && isEnabled ? 0.24 : (activeTint == nil ? 0.06 : 0.18)),
                                lineWidth: 0.75
                            )
                    }
            }
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .scaleEffect(configuration.isPressed && isEnabled ? 0.89 : (isHovered && isEnabled ? 1.07 : 1.0))
            .opacity(isEnabled ? 1.0 : 0.42)
            .animation(.spring(response: 0.22, dampingFraction: 0.66), value: isHovered)
            .animation(.spring(response: 0.16, dampingFraction: 0.68), value: configuration.isPressed)
            .onHover { hovering in
                isHovered = hovering
            }
            .pointingHandCursor(enabled: isEnabled)
    }

    private var backgroundColor: Color {
        if let activeTint {
            return activeTint.opacity(isHovered && isEnabled ? 0.34 : 0.20)
        }
        return Color.white.opacity(configuration.isPressed && isEnabled ? 0.22 : (isHovered && isEnabled ? 0.15 : 0.04))
    }
}

/// Interactive pill/capsule button with translucent glass finish, specular border, and spring bounce.
public struct GlassPillButtonStyle: ButtonStyle {
    private let prominent: Bool

    public init(prominent: Bool = false) {
        self.prominent = prominent
    }

    public func makeBody(configuration: Configuration) -> some View {
        GlassPillButtonBody(configuration: configuration, prominent: prominent)
    }
}

private struct GlassPillButtonBody: View {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    let configuration: ButtonStyle.Configuration
    let prominent: Bool

    var body: some View {
        configuration.label
            .padding(.horizontal, prominent ? 10 : 8)
            .padding(.vertical, 4)
            .background {
                Capsule()
                    .fill(
                        prominent
                            ? Color.white.opacity(isHovered && isEnabled ? 0.96 : 0.88)
                            : Color.white.opacity(configuration.isPressed && isEnabled ? 0.22 : (isHovered && isEnabled ? 0.16 : 0.07))
                    )
                    .overlay {
                        Capsule()
                            .strokeBorder(
                                Color.white.opacity(prominent ? 0.55 : (isHovered && isEnabled ? 0.26 : 0.12)),
                                lineWidth: 0.75
                            )
                    }
            }
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed && isEnabled ? 0.93 : (isHovered && isEnabled ? 1.04 : 1.0))
            .opacity(isEnabled ? 1.0 : 0.45)
            .animation(.spring(response: 0.22, dampingFraction: 0.68), value: isHovered)
            .animation(.spring(response: 0.16, dampingFraction: 0.70), value: configuration.isPressed)
            .onHover { hovering in
                isHovered = hovering
            }
            .pointingHandCursor(enabled: isEnabled)
    }
}

/// Frosted Liquid Glass container modifier with subtle specular border and hover lift.
public struct GlassCardModifier: ViewModifier {
    @State private var isHovered = false

    let cornerRadius: CGFloat
    let isHighlighted: Bool

    public func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        Color.white.opacity(
                            isHovered ? 0.115 : (isHighlighted ? 0.085 : 0.060)
                        )
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(isHovered ? 0.26 : 0.14),
                                        Color.white.opacity(0.05)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.8
                            )
                    }
            }
            .animation(.easeOut(duration: 0.16), value: isHovered)
            .onHover { hovering in
                isHovered = hovering
            }
    }
}

public extension View {
    func glassCard(cornerRadius: CGFloat = 11, isHighlighted: Bool = false) -> some View {
        modifier(GlassCardModifier(cornerRadius: cornerRadius, isHighlighted: isHighlighted))
    }
}

/// Shared status appearance descriptor for both the Dynamic Island and menu bar popover.
internal func resolveBridgeStatusAppearance(
    bridgeState: BridgeConnectionState,
    safariStatus: SafariBridgeStatus
) -> (label: String, dotColor: Color, helpText: String) {
    let safariConnected: Bool = {
        if case .connected = safariStatus { return true }
        return false
    }()

    switch bridgeState {
    case .listening(let port, let connectedClients) where connectedClients > 0:
        return (
            safariConnected ? "Extensión + Safari" : "Extensión activa",
            .green,
            safariConnected
                ? "Extensión conectada en 127.0.0.1:\(port) y control por pestañas de Safari activo."
                : "Extensión conectada en 127.0.0.1:\(port) (\(connectedClients) cliente(s))."
        )
    case .listening(let port, _):
        if safariConnected {
            return (
                "Safari activo",
                .green,
                "Control nativo por pestañas de Safari activo. Esperando extensión Chromium en ws://127.0.0.1:\(port)."
            )
        }
        return (
            "Sin extensión",
            .orange,
            "Esperando extensión Chromium en ws://127.0.0.1:\(port)."
        )
    case .stopped:
        return ("Puente detenido", .secondary, "El servidor WebSocket está detenido.")
    case .failed(let reason):
        return ("Error", .red, reason)
    }
}

/// Actionable banner displayed when Safari requires Apple Events or JavaScript permission.
internal struct SafariPermissionBanner: View {
    let safariStatus: SafariBridgeStatus
    let onRetry: () -> Void
    let onOpenAutomationSettings: () -> Void

    var body: some View {
        switch safariStatus {
        case .needsJavaScriptPermission:
            HStack(spacing: 8) {
                Image(systemName: "safari.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.cyan)
                VStack(alignment: .leading, spacing: 1.5) {
                    Text("Control por pestaña en Safari")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("En Safari activa: Desarrollo → Permitir JavaScript desde Eventos Apple.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button("Reintentar", action: onRetry)
                    .buttonStyle(GlassPillButtonStyle())
                    .font(.system(size: 10, weight: .semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .glassCard(cornerRadius: 10, isHighlighted: true)

        case .needsAutomationPermission:
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1.5) {
                    Text("Permiso de Automatización para Safari")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("Habilita My-Sound → Safari en Ajustes del Sistema → Automatización.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button("Abrir Ajustes", action: onOpenAutomationSettings)
                    .buttonStyle(GlassPillButtonStyle())
                    .font(.system(size: 10, weight: .semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .glassCard(cornerRadius: 10, isHighlighted: true)

        case .inactive, .connected:
            EmptyView()
        }
    }
}
