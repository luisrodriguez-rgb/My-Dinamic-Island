import AppKit
import Foundation
import MySoundCore
import SwiftUI

enum MixerRowIcon {
    case application(NSImage?)
    case favicon(URL?)
}

struct MixerRowBadge {
    enum Style {
        case neutral
        case active
        case warning
        case error
    }

    let text: String
    let style: Style
    let helpText: String?

    init(text: String, style: Style, helpText: String? = nil) {
        self.text = text
        self.style = style
        self.helpText = helpText
    }
}

/// Reusable mixer channel row supporting both macOS applications and browser tabs.
struct MixerRowView: View {
    let title: String
    let icon: MixerRowIcon
    let isActive: Bool
    let badge: MixerRowBadge?
    let gain: Float
    let isMuted: Bool
    let onGainChange: (Float) -> Void
    let onToggleMute: () -> Void

    init(
        title: String,
        icon: MixerRowIcon,
        isActive: Bool,
        badge: MixerRowBadge? = nil,
        gain: Float,
        isMuted: Bool,
        onGainChange: @escaping (Float) -> Void,
        onToggleMute: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.isActive = isActive
        self.badge = badge
        self.gain = gain
        self.isMuted = isMuted
        self.onGainChange = onGainChange
        self.onToggleMute = onToggleMute
    }

    init(
        app: AudioApp,
        icon: NSImage?,
        onGainChange: @escaping (Float) -> Void,
        onToggleMute: @escaping () -> Void
    ) {
        let badge: MixerRowBadge?
        if app.permissionWarning {
            badge = MixerRowBadge(
                text: "Sin permiso",
                style: .warning,
                helpText: "Activa el permiso de grabación de audio del sistema para controlar \(app.name)."
            )
        } else if app.isTapActive {
            badge = MixerRowBadge(
                text: "Tap activo",
                style: .active,
                helpText: "Process Tap de CoreAudio activo."
            )
        } else {
            badge = nil
        }

        self.init(
            title: app.name,
            icon: .application(icon),
            isActive: app.isRunningOutput || app.isTapActive,
            badge: badge,
            gain: app.gain,
            isMuted: app.isMuted,
            onGainChange: onGainChange,
            onToggleMute: onToggleMute
        )
    }

    init(
        tab: BrowserTab,
        onGainChange: @escaping (Float) -> Void,
        onToggleMute: @escaping () -> Void
    ) {
        let parsedURL = tab.favIconUrl.flatMap(Self.sanitizedFaviconURL)
        let badge: MixerRowBadge?
        switch tab.captureState {
        case .needsActivation:
            badge = MixerRowBadge(
                text: "Activar en extensión",
                style: .warning,
                helpText: tab.errorMessage ?? "Haz clic en el icono de My-Sound en \(tab.browserName) para activar la captura."
            )
        case .error:
            badge = MixerRowBadge(
                text: "Error",
                style: .error,
                helpText: tab.errorMessage ?? "No se pudo capturar el audio de esta pestaña."
            )
        case .active:
            badge = MixerRowBadge(text: tab.browserName, style: .active)
        case .idle:
            badge = MixerRowBadge(text: tab.browserName, style: .neutral)
        }

        self.init(
            title: tab.title.isEmpty ? "Pestaña sin título" : tab.title,
            icon: .favicon(parsedURL),
            isActive: tab.audible || tab.captureState == .active,
            badge: badge,
            gain: tab.gain,
            isMuted: tab.isMuted,
            onGainChange: onGainChange,
            onToggleMute: onToggleMute
        )
    }

    var body: some View {
        HStack(spacing: 8) {
            iconView
                .frame(width: 24, height: 24)
                .overlay(alignment: .bottomTrailing) {
                    if isActive {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                            .overlay {
                                Circle()
                                    .strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.2)
                            }
                            .offset(x: 2, y: 2)
                    }
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isMuted ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let badge {
                    badgeView(badge)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Button(action: onToggleMute) {
                    Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isMuted ? Color.secondary : Color.primary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isMuted ? "Reactivar sonido" : "Silenciar")

                VolumeSliderView(
                    value: gain,
                    isMuted: isMuted,
                    accessibilityLabel: title,
                    onChange: onGainChange
                )
                .frame(width: 112)

                Text(readoutText)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(readoutColor)
                    .frame(width: 40, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        }
    }

    @ViewBuilder
    private var iconView: some View {
        switch icon {
        case .application(let nsImage):
            if let nsImage {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.07))
                    )
            }

        case .favicon(let url):
            if let url {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    case .empty, .failure:
                        faviconFallback
                    @unknown default:
                        faviconFallback
                    }
                }
            } else {
                faviconFallback
            }
        }
    }

    private var faviconFallback: some View {
        Image(systemName: "globe")
            .font(.system(size: 14))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
            )
    }

    @ViewBuilder
    private func badgeView(_ badge: MixerRowBadge) -> some View {
        let style = badgeAppearance(for: badge.style)
        HStack(spacing: 3) {
            if badge.style == .warning || badge.style == .error {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 8.5))
            }
            Text(badge.text)
                .font(.system(size: 9.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(style.foreground)
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        .background(
            Capsule()
                .fill(style.background)
        )
        .help(badge.helpText ?? badge.text)
    }

    private func badgeAppearance(for style: MixerRowBadge.Style) -> (foreground: Color, background: Color) {
        switch style {
        case .neutral:
            return (.secondary, Color.primary.opacity(0.07))
        case .active:
            return (.green, Color.green.opacity(0.14))
        case .warning:
            return (.orange, Color.orange.opacity(0.16))
        case .error:
            return (.red, Color.red.opacity(0.15))
        }
    }

    private var readoutText: String {
        if isMuted {
            return "Mute"
        }
        let percentage = Int((GainLimits.clamp(gain) * 100).rounded())
        return "\(percentage)%"
    }

    private var readoutColor: Color {
        if isMuted {
            return .secondary
        }
        if GainLimits.clamp(gain) > GainLimits.unity + 0.005 {
            return .orange
        }
        return .primary
    }

    private static func sanitizedFaviconURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "data" else {
            return nil
        }
        return url
    }
}
