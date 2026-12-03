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
    let currentTime: Double?
    let duration: Double?
    let onGainChange: (Float) -> Void
    let onToggleMute: () -> Void
    let onTogglePlayPause: (() -> Void)?
    let onSeekBy: ((Double) -> Void)?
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
        currentTime: Double? = nil,
        duration: Double? = nil,
        onGainChange: @escaping (Float) -> Void,
        onToggleMute: @escaping () -> Void,
        onTogglePlayPause: (() -> Void)? = nil,
        onSeekBy: ((Double) -> Void)? = nil,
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
        self.currentTime = currentTime
        self.duration = duration
        self.onGainChange = onGainChange
        self.onToggleMute = onToggleMute
        self.onTogglePlayPause = onTogglePlayPause
        self.onSeekBy = onSeekBy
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
        onSeekBy: ((Double) -> Void)? = nil,
        onFocusTab: (() -> Void)? = nil
    ) {
        let parsedURL = (tab.favIconUrl ?? tab.artworkUrl).flatMap(Self.sanitizedFaviconURL)

        let badge: MixerRowBadge?
        switch tab.captureState {
        case .needsActivation:
            let isSafari = tab.browserName == "Safari"
            badge = MixerRowBadge(
                text: isSafari ? "Boost >100%: clic en pestaña" : "Boost >100%: clic en extensión",
                style: .warning,
                helpText: tab.errorMessage ?? (
                    isSafari
                        ? "Haz clic brevemente dentro de la pestaña de Safari para habilitar Boost >100%."
                        : "Haz clic en el icono de My-Sound en \(tab.browserName) para activar Boost >100%."
                )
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

        let supportsPlayPause = tab.supportsPlaybackControls
        let supportsSeek = tab.supportsSeekControls

        self.init(
            title: tab.title.isEmpty ? "Pestaña sin título" : tab.title,
            subtitle: subtitle,
            icon: .favicon(parsedURL),
            isActive: tab.audible || tab.isPlaying == true,
            badge: badge,
            gain: tab.gain,
            isMuted: tab.isMuted,
            isPlaying: tab.isPlaying ?? (tab.audible ? true : nil),
            currentTime: tab.currentTime,
            duration: tab.duration,
            onGainChange: onGainChange,
            onToggleMute: onToggleMute,
            onTogglePlayPause: supportsPlayPause ? onTogglePlayPause : nil,
            onSeekBy: supportsSeek ? onSeekBy : nil,
            onFocus: onFocusTab
        )
    }

    var body: some View {
        VStack(spacing: 6) {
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
                                        .strokeBorder(Color.black.opacity(0.85), lineWidth: 1.2)
                                }
                                .offset(x: 2, y: 2)
                        }
                    }
                    .onTapGesture {
                        onFocus?()
                    }
                    .pointingHandCursor(enabled: onFocus != nil)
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
                    Button(action: onToggleMute) {
                        Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isMuted ? Color.secondary : Color.primary)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(GlassIconButtonStyle(size: 24, cornerRadius: 7, activeTint: isMuted ? .red : nil))
                    .help(isMuted ? "Reactivar sonido" : "Silenciar")

                    VolumeSliderView(
                        value: gain,
                        isMuted: isMuted,
                        accessibilityLabel: title,
                        onChange: onGainChange
                    )
                    .frame(width: 108)

                    Text(readoutText)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(readoutColor)
                        .frame(width: 38, alignment: .trailing)
                }
            }

            if onTogglePlayPause != nil || onSeekBy != nil {
                Divider()
                    .overlay(Color.white.opacity(0.08))

                inlineMediaBar
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .glassCard(cornerRadius: 11, isHighlighted: isActive && !isMuted)
    }

    private var inlineMediaBar: some View {
        HStack(spacing: 6) {
            if let onSeekBy {
                Button {
                    onSeekBy(-10)
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .buttonStyle(GlassIconButtonStyle(size: 22, cornerRadius: 6))
                .help("Retroceder 10 s")
            }

            if let onTogglePlayPause {
                Button(action: onTogglePlayPause) {
                    HStack(spacing: 4) {
                        Image(systemName: (isPlaying ?? true) ? "pause.fill" : "play.fill")
                            .font(.system(size: 9.5, weight: .bold))
                            .contentTransition(.symbolEffect(.replace))
                        Text((isPlaying ?? true) ? "Pausar" : "Reanudar")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.black)
                }
                .buttonStyle(GlassPillButtonStyle(prominent: true))
                .help((isPlaying ?? true) ? "Pausar sin cambiar de pestaña" : "Reanudar sin cambiar de pestaña")
            }

            if let onSeekBy {
                Button {
                    onSeekBy(10)
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .buttonStyle(GlassIconButtonStyle(size: 22, cornerRadius: 6))
                .help("Adelantar 10 s")
            }

            if let duration, duration > 0, let currentTime {
                let progress = min(1, max(0, currentTime / duration))
                HStack(spacing: 5) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.14))
                            Capsule()
                                .fill(Color.white.opacity(0.85))
                                .frame(width: max(3, geo.size.width * progress))
                        }
                    }
                    .frame(height: 3)

                    Text("\(Self.formatDuration(currentTime))/\(Self.formatDuration(duration))")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                .padding(.leading, 2)
            } else {
                Spacer(minLength: 0)
            }

            if let onFocus {
                Button(action: onFocus) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(GlassIconButtonStyle(size: 22, cornerRadius: 6))
                .help("Ir a esta pestaña")
            }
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

    private static func formatDuration(_ seconds: Double) -> String {
        guard let clamped = GainLimits.clampMediaSeconds(seconds) else { return "0:00" }
        let total = Int(clamped.rounded(.down))
        let hours = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
}
