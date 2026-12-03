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
    let subtitle: String?
    let icon: MixerRowIcon
    let isActive: Bool
    let badge: MixerRowBadge?
    let gain: Float
    let isMuted: Bool
    let isPlaying: Bool?
    let onGainChange: (Float) -> Void
    let onToggleMute: () -> Void
    let onTogglePlayPause: (() -> Void)?
    let onFocus: (() -> Void)?

    init(
        title: String,
        subtitle: String? = nil,
        icon: MixerRowIcon,
        isActive: Bool,
        badge: MixerRowBadge? = nil,
        gain: Float,
        isMuted: Bool,
        isPlaying: Bool? = nil,
        onGainChange: @escaping (Float) -> Void,
        onToggleMute: @escaping () -> Void,
        onTogglePlayPause: (() -> Void)? = nil,
        onFocus: (() -> Void)? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.isActive = isActive
        self.badge = badge
        self.gain = gain
        self.isMuted = isMuted
        self.isPlaying = isPlaying
        self.onGainChange = onGainChange
        self.onToggleMute = onToggleMute
        self.onTogglePlayPause = onTogglePlayPause
        self.onFocus = onFocus
    }

    init(
        app: AudioApp,
        icon: NSImage?,
        onGainChange: @escaping (Float) -> Void,
        onToggleMute: @escaping () -> Void
    ) {
        let badge: MixerRowBadge?
        if let tapError = app.tapError, !tapError.isEmpty {
            badge = MixerRowBadge(
                text: "Error de tap",
                style: .error,
                helpText: tapError
            )
        } else if app.permissionWarning {
            badge = MixerRowBadge(
                text: "Sin permiso",
                style: .warning,
                helpText: "Activa el permiso de grabación de audio del sistema para controlar \(app.name)."
            )
        } else {
            badge = nil
        }

        let subtitle = app.isRunningOutput ? nil : "En pausa"

        self.init(
            title: app.name,
            subtitle: subtitle,
            icon: .application(icon),
            isActive: app.isRunningOutput,
            badge: badge,
            gain: app.gain,
            isMuted: app.isMuted,
            onGainChange: onGainChange,
            onToggleMute: onToggleMute
        )
    }

    init(
        tab: BrowserTab,
        showBrowserName: Bool = false,
        onGainChange: @escaping (Float) -> Void,
        onToggleMute: @escaping () -> Void,
        onTogglePlayPause: (() -> Void)? = nil,
        onFocusTab: (() -> Void)? = nil
    ) {
        let parsedURL = (tab.favIconUrl ?? tab.artworkUrl).flatMap(Self.sanitizedFaviconURL)

        let badge: MixerRowBadge?
        switch tab.captureState {
        case .needsActivation:
            badge = MixerRowBadge(
                text: "Boost >100%: clic en extensión",
                style: .warning,
                helpText: tab.errorMessage ?? "Haz clic en el icono de My-Sound en \(tab.browserName) para activar Boost >100%."
            )
        case .error:
            badge = MixerRowBadge(
                text: "Error",
                style: .error,
                helpText: tab.errorMessage ?? "No se pudo capturar el audio de esta pestaña."
            )
        case .active, .idle:
            badge = nil
        }

        var subtitleParts: [String] = []
        if let domain = tab.displayDomain {
            subtitleParts.append(domain)
        }
        if showBrowserName {
            subtitleParts.append(tab.browserName)
        }
        let subtitle = subtitleParts.isEmpty ? nil : subtitleParts.joined(separator: " · ")

        let supportsPlayPause = tab.hasMedia == true || tab.isPlaying != nil || tab.audible

        self.init(
            title: tab.title.isEmpty ? "Pestaña sin título" : tab.title,
            subtitle: subtitle,
            icon: .favicon(parsedURL),
            isActive: tab.audible || tab.isPlaying == true,
            badge: badge,
            gain: tab.gain,
            isMuted: tab.isMuted,
            isPlaying: tab.isPlaying ?? (tab.audible ? true : nil),
            onGainChange: onGainChange,
            onToggleMute: onToggleMute,
            onTogglePlayPause: supportsPlayPause ? onTogglePlayPause : nil,
            onFocus: onFocusTab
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
                                    .strokeBorder(Color.black, lineWidth: 1.2)
                            }
                            .offset(x: 2, y: 2)
                    }
                }
                .onTapGesture {
                    onFocus?()
                }
                .help(onFocus == nil ? title : "Ir a «\(title)»")

            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isMuted ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let badge {
                    badgeView(badge)
                } else if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 5) {
                if let onTogglePlayPause {
                    Button(action: onTogglePlayPause) {
                        Image(systemName: (isPlaying ?? true) ? "pause.fill" : "play.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.9))
                            .frame(width: 20, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help((isPlaying ?? true) ? "Pausar sin cambiar de pestaña" : "Reanudar reproducción")
                }

                Button(action: onToggleMute) {
                    Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isMuted ? Color.secondary : Color.primary)
                        .frame(width: 20, height: 22)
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
                .frame(width: 104)

                Text(readoutText)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(readoutColor)
                    .frame(width: 38, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(0.065))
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
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
            }

        case .favicon(let url):
            SafeFaviconImage(url: url) {
                faviconFallback
            }
        }
    }

    private var faviconFallback: some View {
        Image(systemName: "globe")
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
            )
    }

    @ViewBuilder
    private func badgeView(_ badge: MixerRowBadge) -> some View {
        let style = badgeAppearance(for: badge.style)
        HStack(spacing: 3) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 8.5))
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
        case .warning:
            return (.orange, Color.orange.opacity(0.18))
        case .error:
            return (.red, Color.red.opacity(0.18))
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

    /// Allows only public HTTPS favicons (blocking local/private IPs to prevent SSRF)
    /// and size-bounded raster `data:image/*` URIs.
    internal static func sanitizedFaviconURL(_ raw: String) -> URL? {
        SafeFaviconValidator.sanitizedURL(raw)
    }
}
