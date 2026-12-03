import AppKit
import MySoundCore
import SwiftUI

/// Dynamic Island SwiftUI view anchored at the MacBook notch.
///
/// Renders either a compact notch-hugged status pill (showing active icon + animated equalizer
/// when audio is playing) or the full expanded media + per-app/per-tab volume mixer.
public struct NotchIslandView: View {
    private let viewModel: MixerViewModel
    private let isExpanded: Bool
    private let notchSize: CGSize
    private let hasPhysicalNotch: Bool
    private let onExpand: () -> Void
    private let onCollapse: () -> Void

    public static let expandedWidth: CGFloat = 420
    public static let collapsedWingWidth: CGFloat = 34

    public init(
        viewModel: MixerViewModel,
        isExpanded: Bool,
        notchSize: CGSize,
        hasPhysicalNotch: Bool,
        onExpand: @escaping () -> Void,
        onCollapse: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.isExpanded = isExpanded
        self.notchSize = notchSize
        self.hasPhysicalNotch = hasPhysicalNotch
        self.onExpand = onExpand
        self.onCollapse = onCollapse
    }

    public var body: some View {
        Group {
            if isExpanded {
                expandedContent
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            } else {
                collapsedContent
                    .transition(.opacity)
            }
        }
        .background {
            islandShape
                .fill(Color.black)
                .overlay {
                    islandShape
                        .strokeBorder(
                            Color.white.opacity(isExpanded ? 0.14 : (hasPhysicalNotch ? 0.0 : 0.12)),
                            lineWidth: 0.8
                        )
                }
        }
        .clipShape(islandShape)
        .environment(\.colorScheme, .dark)
        .animation(.spring(response: 0.32, dampingFraction: 0.84), value: isExpanded)
        .animation(.spring(response: 0.30, dampingFraction: 0.86), value: viewModel.hasActiveAudio)
    }

    private var islandShape: UnevenRoundedRectangle {
        let topRadius: CGFloat = hasPhysicalNotch ? 0 : (isExpanded ? 16 : 12)
        let bottomRadius: CGFloat = isExpanded ? 22 : 12
        return UnevenRoundedRectangle(
            topLeadingRadius: topRadius,
            bottomLeadingRadius: bottomRadius,
            bottomTrailingRadius: bottomRadius,
            topTrailingRadius: topRadius,
            style: .continuous
        )
    }

    // MARK: - Collapsed Notch Pill

    private var collapsedContent: some View {
        let showWings = viewModel.hasActiveAudio
        let totalWidth = showWings
            ? notchSize.width + (Self.collapsedWingWidth * 2)
            : notchSize.width

        return HStack(spacing: 0) {
            if showWings {
                collapsedLeftWing
                    .frame(width: Self.collapsedWingWidth, height: notchSize.height)
            }

            Color.clear
                .frame(width: notchSize.width, height: notchSize.height)

            if showWings {
                EqualizerBarsView(isAnimating: viewModel.hasActiveAudio && !isExpanded)
                    .frame(width: Self.collapsedWingWidth, height: notchSize.height)
            }
        }
        .frame(width: totalWidth, height: notchSize.height)
        .contentShape(Rectangle())
        .onTapGesture {
            onExpand()
        }
        .help("Abrir My-Sound (⌃⌥M)")
    }

    @ViewBuilder
    private var collapsedLeftWing: some View {
        if let mediaTab = viewModel.primaryMediaTab,
           let url = (mediaTab.artworkUrl ?? mediaTab.favIconUrl).flatMap(SafeFaviconValidator.sanitizedURL) {
            SafeFaviconImage(url: url) {
                Image(systemName: "music.note")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 18, height: 18)
        } else if let appIcon = viewModel.primaryActiveAppIcon {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 18, height: 18)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else {
            Image(systemName: "waveform")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
        }
    }

    // MARK: - Expanded Dynamic Island

    private var expandedContent: some View {
        VStack(spacing: 0) {
            Color.clear
                .frame(height: hasPhysicalNotch ? max(10, notchSize.height) : 8)

            headerBar
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

            Divider().overlay(Color.white.opacity(0.08))

            if case .possiblyDenied(let appName) = viewModel.permissionStatus {
                permissionWarningBanner(appName: appName)
                Divider().overlay(Color.white.opacity(0.08))
            }

            if let startupError = viewModel.startupError {
                startupErrorBanner(message: startupError)
                Divider().overlay(Color.white.opacity(0.08))
            }

            if let mediaTab = viewModel.primaryMediaTab {
                mediaControlStrip(for: mediaTab)
                Divider().overlay(Color.white.opacity(0.08))
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    appsSection
                    tabsSection
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .frame(minHeight: 150, maxHeight: 280)

            Divider().overlay(Color.white.opacity(0.08))

            footerBar
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
        }
        .frame(width: Self.expandedWidth)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.accentColor.gradient)
                    )

                Text("My-Sound")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }

            bridgeStatusPill

            Spacer(minLength: 4)

            Text("⌃⌥M")
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                )
                .help("Atajo global para mostrar/ocultar desde cualquier escritorio")

            Button {
                viewModel.toggleMuteAll()
            } label: {
                Image(systemName: viewModel.isAnyUnmuted ? "speaker.slash" : "speaker.wave.2")
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!viewModel.hasControllableItems)
            .keyboardShortcut("m", modifiers: .command)
            .help(viewModel.isAnyUnmuted ? "Silenciar todo (⌘M)" : "Reactivar todo (⌘M)")

            Button {
                viewModel.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("r", modifiers: .command)
            .help("Actualizar canales (⌘R)")

            Button(action: onCollapse) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Ocultar isla (Esc)")
        }
    }

    private var bridgeStatusPill: some View {
        let info = bridgeStatusAppearance
        return HStack(spacing: 4) {
            Circle()
                .fill(info.dotColor)
                .frame(width: 6, height: 6)

            Text(info.label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.white.opacity(0.08)))
        .help(info.helpText)
    }

    private var bridgeStatusAppearance: (label: String, dotColor: Color, helpText: String) {
        switch viewModel.bridgeState {
        case .listening(let port, let connectedClients) where connectedClients > 0:
            return (
                "Extensión activa",
                .green,
                "Extensión conectada en 127.0.0.1:\(port) (\(connectedClients) cliente(s))."
            )
        case .listening(let port, _):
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

    // MARK: - Media Control Strip

    private func mediaControlStrip(for tab: BrowserTab) -> some View {
        let artworkURL = (tab.artworkUrl ?? tab.favIconUrl).flatMap(SafeFaviconValidator.sanitizedURL)
        let title = (tab.mediaTitle?.isEmpty == false ? tab.mediaTitle : nil) ?? tab.title
        let subtitle = (tab.mediaArtist?.isEmpty == false ? tab.mediaArtist : nil) ?? tab.displayDomain ?? tab.browserName
        let playing = tab.isPlaying ?? tab.audible

        return VStack(spacing: 7) {
            HStack(spacing: 10) {
                SafeFaviconImage(url: artworkURL) {
                    Image(systemName: "play.rectangle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 36, height: 36)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.1))
                        )
                }
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    Button {
                        viewModel.seekTab(tab: tab, deltaSeconds: -10)
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Retroceder 10 s")

                    Button {
                        viewModel.toggleTabPlayPause(tab: tab)
                    } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.white))
                    }
                    .buttonStyle(.plain)
                    .help(playing ? "Pausar sin salir de tu escritorio" : "Reproducir")

                    Button {
                        viewModel.seekTab(tab: tab, deltaSeconds: 10)
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Adelantar 10 s")

                    Button {
                        viewModel.focusTab(tab: tab)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Ir a esta pestaña en \(tab.browserName)")
                }
            }

            if let duration = tab.duration, duration > 0, let current = tab.currentTime {
                let progress = min(1, max(0, current / duration))
                HStack(spacing: 6) {
                    Text(Self.formatDuration(current))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.16))
                            Capsule()
                                .fill(Color.white.opacity(0.85))
                                .frame(width: max(4, geo.size.width * progress))
                        }
                    }
                    .frame(height: 3)

                    Text(Self.formatDuration(duration))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.04))
    }

    // MARK: - Banners & Sections

    private func permissionWarningBanner(appName: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text("Permiso de audio requerido")
                    .font(.system(size: 11, weight: .semibold))
                Text("Activa My-Sound en Ajustes del Sistema para controlar \(appName).")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            Button("Abrir Ajustes") {
                viewModel.openSystemAudioPermissions()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.14))
    }

    private func startupErrorBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.system(size: 10.5))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.14))
    }

    private var appsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(title: "Aplicaciones", count: viewModel.apps.count, systemImage: "macwindow")

            if viewModel.apps.isEmpty {
                emptyStateCard(
                    systemImage: "speaker.wave.2",
                    title: "Sin aplicaciones con audio activo",
                    subtitle: "Reproduce audio en Safari, Spotify o Zoom para ajustarlo aquí."
                )
            } else {
                VStack(spacing: 6) {
                    ForEach(viewModel.apps) { app in
                        MixerRowView(
                            app: app,
                            icon: viewModel.appIcon(for: app),
                            onGainChange: { gain in
                                viewModel.setAppVolume(appID: app.id, gain: gain)
                            },
                            onToggleMute: {
                                viewModel.toggleAppMute(appID: app.id)
                            }
                        )
                    }
                }
            }
        }
    }

    private var tabsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(title: "Pestañas del Navegador", count: viewModel.tabs.count, systemImage: "globe")

            if viewModel.tabs.isEmpty {
                emptyStateCard(
                    systemImage: "puzzlepiece.extension",
                    title: "Sin pestañas reproduciendo audio",
                    subtitle: "Controla volumen, pausa y ±10s en YouTube, Meet o cursos sin cambiar de escritorio."
                )
            } else {
                VStack(spacing: 6) {
                    ForEach(viewModel.tabs) { tab in
                        MixerRowView(
                            tab: tab,
                            showBrowserName: viewModel.hasMultipleBrowsers,
                            onGainChange: { gain in
                                viewModel.setTabVolume(tab: tab, gain: gain)
                            },
                            onToggleMute: {
                                viewModel.toggleTabMute(tab: tab)
                            },
                            onTogglePlayPause: {
                                viewModel.toggleTabPlayPause(tab: tab)
                            },
                            onFocusTab: {
                                viewModel.focusTab(tab: tab)
                            }
                        )
                    }
                }
            }
        }
    }

    private func sectionHeader(title: String, count: Int, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            if count > 0 {
                Text("\(count)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.white.opacity(0.1)))
            }
            Spacer()
        }
    }

    private func emptyStateCard(systemImage: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.white.opacity(0.05))
        )
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button("Restablecer todo") {
                viewModel.resetAll()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11, weight: .medium))
            .disabled(!viewModel.hasControllableItems)
            .keyboardShortcut("0", modifiers: .command)
            .help("Restablece todas las apps y pestañas al 100% (⌘0)")

            Button("Permisos") {
                viewModel.openSystemAudioPermissions()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

            Spacer()

            Button("Salir") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .keyboardShortcut("q", modifiers: .command)
            .help("Cerrar My-Sound y liberar todos los taps (⌘Q)")
        }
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

/// Lightweight 3-bar audio equalizer animation that pauses completely when idle or expanded.
private struct EqualizerBarsView: View {
    let isAnimating: Bool

    var body: some View {
        if isAnimating {
            TimelineView(.animation(minimumInterval: 1.0 / 15.0)) { context in
                bars(time: context.date.timeIntervalSinceReferenceDate)
            }
        } else {
            bars(time: 0)
        }
    }

    private func bars(time: TimeInterval) -> some View {
        HStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { index in
                let phase = time * (4.2 + Double(index) * 1.1) + Double(index) * 1.4
                let normalized = isAnimating ? (0.35 + 0.65 * (0.5 + 0.5 * sin(phase))) : 0.45
                Capsule()
                    .fill(Color.green)
                    .frame(width: 2.5, height: 4 + CGFloat(normalized) * 9)
            }
        }
    }
}
