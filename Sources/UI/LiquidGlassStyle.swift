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
        if nsView.material != material {
            nsView.material = material
        }
        if nsView.blendingMode != blendingMode {
            nsView.blendingMode = blendingMode
        }
        if nsView.state != .active {
            nsView.state = .active
        }
        if nsView.isEmphasized != isEmphasized {
            nsView.isEmphasized = isEmphasized
        }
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

/// Reference-counted `NSCursor.pointingHand` stack manager with zero AppKit subview allocations.
@MainActor
internal final class PointingCursorCoordinator {
    static let shared = PointingCursorCoordinator()
    private var activeCount = 0

    func push() {
        activeCount += 1
        if activeCount == 1 {
            NSCursor.pointingHand.push()
        }
    }

    func pop() {
        guard activeCount > 0 else { return }
        activeCount -= 1
        if activeCount == 0 {
            NSCursor.pop()
        }
    }
}

private struct PointingCursorModifier: ViewModifier {
    let enabled: Bool
    @State private var isHovered = false
    @State private var didPush = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                isHovered = hovering
                syncCursorState(active: hovering && enabled)
            }
            .onChange(of: enabled) { _, newValue in
                syncCursorState(active: isHovered && newValue)
            }
            .onDisappear {
                isHovered = false
                syncCursorState(active: false)
            }
    }

    private func syncCursorState(active: Bool) {
        guard active != didPush else { return }
        didPush = active
        if active {
            PointingCursorCoordinator.shared.push()
        } else {
            PointingCursorCoordinator.shared.pop()
        }
    }
}

public extension View {
    /// Displays the pointing-hand cursor over interactive elements without leaking cursor state.
    func pointingHandCursor(enabled: Bool = true) -> some View {
        modifier(PointingCursorModifier(enabled: enabled))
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
    @State private var didPushCursor = false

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
                syncCursor(active: hovering && isEnabled)
            }
            .onChange(of: isEnabled) { _, enabled in
                syncCursor(active: isHovered && enabled)
            }
            .onDisappear {
                isHovered = false
                syncCursor(active: false)
            }
    }

    private func syncCursor(active: Bool) {
        guard active != didPushCursor else { return }
        didPushCursor = active
        if active {
            PointingCursorCoordinator.shared.push()
        } else {
            PointingCursorCoordinator.shared.pop()
        }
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
    @State private var didPushCursor = false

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
                syncCursor(active: hovering && isEnabled)
            }
            .onChange(of: isEnabled) { _, enabled in
                syncCursor(active: isHovered && enabled)
            }
            .onDisappear {
                isHovered = false
                syncCursor(active: false)
            }
    }

    private func syncCursor(active: Bool) {
        guard active != didPushCursor else { return }
        didPushCursor = active
        if active {
            PointingCursorCoordinator.shared.push()
        } else {
            PointingCursorCoordinator.shared.pop()
        }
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
