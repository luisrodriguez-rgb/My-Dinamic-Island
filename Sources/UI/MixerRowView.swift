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

    private static let maxDataFaviconBytes = 65_536
    private static let allowedDataImagePrefixes = [
        "data:image/png;",
        "data:image/jpeg;",
        "data:image/jpg;",
        "data:image/webp;",
        "data:image/gif;",
        "data:image/x-icon;",
        "data:image/vnd.microsoft.icon;"
    ]

    /// Allows only public HTTPS favicons (blocking local/private IPs to prevent SSRF)
    /// and size-bounded raster `data:image/*` URIs.
    internal static func sanitizedFaviconURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased() else {
            return nil
        }

        if scheme == "data" {
            guard trimmed.utf8.count <= maxDataFaviconBytes else { return nil }
            let lower = trimmed.lowercased()
            guard allowedDataImagePrefixes.contains(where: { lower.hasPrefix($0) }) else {
                return nil
            }
            return url
        }

        guard scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty,
              !isPrivateOrLocalHost(host) else {
            return nil
        }

        return url
    }

    private static func isPrivateOrLocalHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") {
            return true
        }
        // Reject single-label hosts or integer/hex IP encodings (e.g. 2130706433 / 0x7f000001).
        if !host.contains(".") && !host.contains(":") {
            return true
        }
        if isDisallowedIPv4(host) {
            return true
        }
        let unbracketed = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if unbracketed.contains(":") {
            if unbracketed == "::1" || unbracketed == "::" ||
               unbracketed.hasPrefix("fe80") ||
               unbracketed.hasPrefix("fc") ||
               unbracketed.hasPrefix("fd") ||
               unbracketed.hasPrefix("::ffff:") {
                return true
            }
        }
        return false
    }

    private static func isDisallowedIPv4(_ host: String) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(4)
        for part in octets {
            guard let byte = UInt8(part) else {
                // Non-decimal dotted quad (e.g. hex/octal obfuscated IPv4) -> reject conservatively if numeric-like.
                return part.hasPrefix("0x") || part.hasPrefix("0X")
            }
            bytes.append(byte)
        }
        let a = bytes[0]
        let b = bytes[1]
        if a == 0 || a == 10 || a == 127 { return true }
        if a == 169 && b == 254 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        if a == 100 && (64...127).contains(b) { return true }
        return false
    }
}
