import AppKit
import MySoundCore
import Observation
import SwiftUI

/// Observable presentation state mutated by `NotchIslandController` to drive smooth
/// spring morphs inside a single persistent `NSHostingView<NotchIslandView>`.
@MainActor
@Observable
public final class IslandPresentationState {
    public var isExpanded: Bool = false
    public var isHoveringNotch: Bool = false
    public var notchSize: CGSize = CGSize(width: 180, height: 32)
    public var hasPhysicalNotch: Bool = true
    public var expandedHeight: CGFloat = 320

    public init() {}
}

/// Liquid Glass Dynamic Island SwiftUI view anchored seamlessly at the MacBook notch.
public struct NotchIslandView: View {
    private let viewModel: MixerViewModel
    private let presentation: IslandPresentationState
    private let onExpand: () -> Void
    private let onCollapse: () -> Void

    public static let expandedWidth: CGFloat = 432
    public static let collapsedWingWidth: CGFloat = 28
    public static let canvasHorizontalPadding: CGFloat = 20
    public static let canvasBottomPadding: CGFloat = 28

    public init(
        viewModel: MixerViewModel,
        presentation: IslandPresentationState,
        onExpand: @escaping () -> Void,
        onCollapse: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.presentation = presentation
        self.onExpand = onExpand
        self.onCollapse = onCollapse
    }

    public static func collapsedWidth(notchSize: CGSize, hasActiveAudio: Bool) -> CGFloat {
        hasActiveAudio ? notchSize.width + (collapsedWingWidth * 2) : notchSize.width
    }

    private static func nonScrollExpandedHeight(for viewModel: MixerViewModel, notchHeight: CGFloat, hasPhysicalNotch: Bool) -> CGFloat {
        let topClearance: CGFloat = hasPhysicalNotch ? max(10, notchHeight) : 10
        let headerHeight: CGFloat = 40
        let permissionBannerHeight: CGFloat = {
            if case .possiblyDenied = viewModel.permissionStatus { return 54 }
            return 0
        }()
        let errorBannerHeight: CGFloat = viewModel.startupError == nil ? 0 : 44
        let mediaStripHeight: CGFloat = viewModel.primaryMediaTab == nil ? 0 : 88
        let footerHeight: CGFloat = 42
        let dividers: CGFloat = 4 + (mediaStripHeight > 0 ? 1 : 0) + (permissionBannerHeight > 0 ? 1 : 0) + (errorBannerHeight > 0 ? 1 : 0)
        return topClearance + headerHeight + permissionBannerHeight + errorBannerHeight + mediaStripHeight + footerHeight + dividers
    }

    public static func idealExpandedHeight(for viewModel: MixerViewModel, notchHeight: CGFloat, hasPhysicalNotch: Bool) -> CGFloat {
        let nonScrollHeight = nonScrollExpandedHeight(for: viewModel, notchHeight: notchHeight, hasPhysicalNotch: hasPhysicalNotch)
        let scrollHeight = idealScrollHeight(for: viewModel, notchHeight: notchHeight, hasPhysicalNotch: hasPhysicalNotch)
        return min(540, max(250, nonScrollHeight + scrollHeight))
    }

    public static func idealScrollHeight(for viewModel: MixerViewModel, notchHeight: CGFloat, hasPhysicalNotch: Bool) -> CGFloat {
        let nonScrollHeight = nonScrollExpandedHeight(for: viewModel, notchHeight: notchHeight, hasPhysicalNotch: hasPhysicalNotch)
        let maxBudget = min(290, max(72, 540 - nonScrollHeight))

        let appsBlock: CGFloat = 18 + (viewModel.apps.isEmpty ? 54 : CGFloat(viewModel.apps.count) * 48)
        let tabsRowsHeight: CGFloat = viewModel.tabs.reduce(0) { partial, tab in
            partial + (tab.supportsPlaybackControls ? 86 : 48)
        }
        let tabsBlock: CGFloat = 18 + (viewModel.tabs.isEmpty ? 54 : tabsRowsHeight)
        let total = appsBlock + tabsBlock + 30
        return min(maxBudget, max(72, total))
    }

    public var body: some View {
        let isExpanded = presentation.isExpanded
        let notchSize = presentation.notchSize
        let hasPhysicalNotch = presentation.hasPhysicalNotch
        let showWings = viewModel.hasActiveAudio && !isExpanded

        let targetWidth: CGFloat = isExpanded
            ? Self.expandedWidth
            : Self.collapsedWidth(notchSize: notchSize, hasActiveAudio: showWings)
        let targetHeight: CGFloat = isExpanded
            ? presentation.expandedHeight
            : notchSize.height

        let islandShape = currentShape(isExpanded: isExpanded, hasPhysicalNotch: hasPhysicalNotch)
        let showGlassSurface = isExpanded || !hasPhysicalNotch || showWings

        ZStack(alignment: .top) {
            Color.clear

            ZStack(alignment: .top) {
                if isExpanded {
                    expandedContent(notchSize: notchSize, hasPhysicalNotch: hasPhysicalNotch)
                        .transition(
                            .asymmetric(
                                insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: .top)),
                                removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .top))
                            )
                        )
                } else {
                    collapsedContent(
                        notchSize: notchSize,
                        hasPhysicalNotch: hasPhysicalNotch,
                        showWings: showWings
                    )
                    .transition(.opacity)
                }
            }
            .frame(width: targetWidth, height: targetHeight, alignment: .top)
            .background {
                if showGlassSurface {
                    ZStack {
                        LiquidGlassSurface(
                            shape: islandShape,
                            material: .hudWindow,
                            tintOpacity: isExpanded ? 0.42 : 0.48,
                            borderOpacity: isExpanded ? 1.0 : 0.72
                        )

                        if showWings && hasPhysicalNotch {
                            // Keep hardware camera region optically black under the wings seam.
                            Rectangle()
                                .fill(Color.black.opacity(0.92))
                                .frame(width: notchSize.width, height: notchSize.height)
                        }
                    }
                } else {
                    islandShape
                        .fill(Color.black)
                        .overlay(alignment: .bottom) {
                            if presentation.isHoveringNotch {
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: [.clear, Color.cyan.opacity(0.75), Color.white.opacity(0.85), Color.cyan.opacity(0.75), .clear],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                                    .frame(width: max(48, notchSize.width * 0.56), height: 2)
                                    .padding(.bottom, 2)
                                    .transition(.opacity.combined(with: .scale(scale: 0.7)))
                            }
                        }
                }
            }
            .clipShape(islandShape)
            .shadow(
                color: Color.black.opacity(isExpanded ? 0.44 : (showWings ? 0.24 : 0.0)),
                radius: isExpanded ? 18 : (showWings ? 8 : 0),
                y: isExpanded ? 8 : 3
            )
            .animation(.spring(response: 0.36, dampingFraction: 0.82), value: showWings)
            .animation(.easeOut(duration: 0.18), value: presentation.isHoveringNotch)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
    }

    private func currentShape(isExpanded: Bool, hasPhysicalNotch: Bool) -> UnevenRoundedRectangle {
        let topRadius: CGFloat = hasPhysicalNotch ? 0 : (isExpanded ? 18 : 13)
        let bottomRadius: CGFloat = isExpanded ? 24 : 13
        return UnevenRoundedRectangle(
            topLeadingRadius: topRadius,
            bottomLeadingRadius: bottomRadius,
            bottomTrailingRadius: bottomRadius,
            topTrailingRadius: topRadius,
            style: .continuous
        )
    }

    // MARK: - Collapsed Notch Pill

    private func collapsedContent(notchSize: CGSize, hasPhysicalNotch: Bool, showWings: Bool) -> some View {
        let totalWidth = Self.collapsedWidth(notchSize: notchSize, hasActiveAudio: showWings)

        return HStack(spacing: 0) {
            if showWings {
                collapsedLeftWing
                    .frame(width: Self.collapsedWingWidth, height: notchSize.height)
                    .transition(.opacity.combined(with: .scale(scale: 0.75)))
            }

            if !hasPhysicalNotch && !showWings {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.cyan.gradient)
                    Text("My-Sound")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                }
                .frame(width: notchSize.width, height: notchSize.height)
            } else {
                Color.clear
                    .frame(width: notchSize.width, height: notchSize.height)
            }

            if showWings {
                EqualizerBarsView(
                    isAnimating: viewModel.hasActiveAudio && !presentation.isExpanded,
                    isMuted: !viewModel.isAnyUnmuted
                )
                .frame(width: Self.collapsedWingWidth, height: notchSize.height)
                .transition(.opacity.combined(with: .scale(scale: 0.75)))
            }
        }
        .frame(width: totalWidth, height: notchSize.height)
        .contentShape(Rectangle())
        .pointingHandCursor()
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
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.cyan)
            }
            .frame(width: 16, height: 16)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else if let appIcon = viewModel.primaryActiveAppIcon {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 16, height: 16)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else {
            Image(systemName: "waveform")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.cyan)
        }
    }

    // MARK: - Expanded Dynamic Island

    private func expandedContent(notchSize: CGSize, hasPhysicalNotch: Bool) -> some View {
        VStack(spacing: 0) {
            Color.clear
                .frame(height: hasPhysicalNotch ? max(10, notchSize.height) : 10)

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
                LazyVStack(alignment: .leading, spacing: 11) {
                    appsSection
                    tabsSection
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .frame(
                minHeight: 72,
                maxHeight: Self.idealScrollHeight(
                    for: viewModel,
                    notchHeight: notchSize.height,
                    hasPhysicalNotch: hasPhysicalNotch
                )
            )

            Divider().overlay(Color.white.opacity(0.08))

            footerBar
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        }
        .frame(width: Self.expandedWidth)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color.cyan, Color.blue],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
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
                        .fill(Color.white.opacity(0.09))
                )
                .help("Atajo global para mostrar/ocultar desde cualquier escritorio")

            Button {
                viewModel.toggleMuteAll()
            } label: {
                Image(systemName: viewModel.isAnyUnmuted ? "speaker.slash" : "speaker.wave.2")
                    .font(.system(size: 11.5, weight: .medium))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(GlassIconButtonStyle(size: 24, cornerRadius: 7))
            .disabled(!viewModel.hasControllableItems)
            .keyboardShortcut("m", modifiers: .command)
            .help(viewModel.isAnyUnmuted ? "Silenciar todo (⌘M)" : "Reactivar todo (⌘M)")

            Button {
                viewModel.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(GlassIconButtonStyle(size: 24, cornerRadius: 7))
            .keyboardShortcut("r", modifiers: .command)
            .help("Actualizar canales (⌘R)")

            Button(action: onCollapse) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(GlassIconButtonStyle(size: 24, cornerRadius: 7))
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
        .background(
            Capsule()
                .fill(Color.white.opacity(0.08))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6))
        )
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

    // MARK: - Media Control Hero Strip

    private func mediaControlStrip(for tab: BrowserTab) -> some View {
        let artworkURL = (tab.artworkUrl ?? tab.favIconUrl).flatMap(SafeFaviconValidator.sanitizedURL)
        let title = (tab.mediaTitle?.isEmpty == false ? tab.mediaTitle : nil) ?? tab.title
        let subtitle = (tab.mediaArtist?.isEmpty == false ? tab.mediaArtist : nil) ?? tab.displayDomain ?? tab.browserName
        let playing = tab.isPlaying ?? tab.audible
        let mediaTabs = viewModel.mediaTabs
        let currentIdx = mediaTabs.firstIndex(where: { $0.id == tab.id }).map { $0 + 1 } ?? 1

        return VStack(spacing: 7) {
            HStack(spacing: 10) {
                SafeFaviconImage(url: artworkURL) {
                    Image(systemName: "play.rectangle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 36, height: 36)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.10))
                        )
                }
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onTapGesture {
                    viewModel.focusTab(tab: tab)
                }
                .pointingHandCursor()
                .help("Ir a esta pestaña en \(tab.browserName)")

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

                if mediaTabs.count > 1 {
                    HStack(spacing: 2) {
                        Button {
                            viewModel.cycleMediaTab(offset: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .buttonStyle(GlassIconButtonStyle(size: 18, cornerRadius: 5))
                        .help("Reproductor anterior")

                        Text("\(currentIdx)/\(mediaTabs.count)")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 2)

                        Button {
                            viewModel.cycleMediaTab(offset: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .buttonStyle(GlassIconButtonStyle(size: 18, cornerRadius: 5))
                        .help("Siguiente reproductor")
                    }
                }

                HStack(spacing: 4) {
                    if tab.supportsSeekControls {
                        Button {
                            viewModel.seekTab(tab: tab, deltaSeconds: -10)
                        } label: {
                            Image(systemName: "gobackward.10")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(GlassIconButtonStyle(size: 26, cornerRadius: 8))
                        .help("Retroceder 10 s")
                    }

                    Button {
                        viewModel.toggleTabPlayPause(tab: tab)
                    } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.black)
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.white.opacity(0.94)))
                    }
                    .buttonStyle(GlassIconButtonStyle(size: 28, cornerRadius: 14))
                    .help(playing ? "Pausar sin salir de tu escritorio" : "Reproducir")

                    if tab.supportsSeekControls {
                        Button {
                            viewModel.seekTab(tab: tab, deltaSeconds: 10)
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(GlassIconButtonStyle(size: 26, cornerRadius: 8))
                        .help("Adelantar 10 s")
                    }

                    Button {
                        viewModel.focusTab(tab: tab)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(GlassIconButtonStyle(size: 24, cornerRadius: 7))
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
                                .fill(Color.white.opacity(0.14))
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [Color.cyan, Color.white.opacity(0.95)],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(width: max(4, geo.size.width * progress))
                        }
                    }
                    .frame(height: 3.5)

                    Text(Self.formatDuration(duration))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.045))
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
            .pointingHandCursor()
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
                            onSeekBy: { delta in
                                viewModel.seekTab(tab: tab, deltaSeconds: delta)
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
                    .background(Capsule().fill(Color.white.opacity(0.10)))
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
        .glassCard(cornerRadius: 10)
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            Button("Restablecer todo") {
                viewModel.resetAll()
            }
            .buttonStyle(GlassPillButtonStyle())
            .font(.system(size: 11, weight: .medium))
            .disabled(!viewModel.hasControllableItems)
            .keyboardShortcut("0", modifiers: .command)
            .help("Restablece todas las apps y pestañas al 100% (⌘0)")

            Button("Permisos") {
                viewModel.openSystemAudioPermissions()
            }
            .buttonStyle(GlassPillButtonStyle())
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

            Spacer()

            Button("Salir") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(GlassPillButtonStyle())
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

/// Smooth 4-bar cyan/blue/mint waveform visualizer that pauses cleanly when idle or muted.
private struct EqualizerBarsView: View {
    let isAnimating: Bool
    let isMuted: Bool

    var body: some View {
        if isAnimating && !isMuted {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                bars(time: context.date.timeIntervalSinceReferenceDate)
            }
        } else {
            bars(time: 0)
        }
    }

    private func bars(time: TimeInterval) -> some View {
        HStack(spacing: 2) {
            ForEach(0..<4, id: \.self) { index in
                let phase = time * (4.6 + Double(index) * 1.15) + Double(index) * 1.3
                let normalized = (isAnimating && !isMuted) ? (0.30 + 0.70 * (0.5 + 0.5 * sin(phase))) : 0.25
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: isMuted ? [.gray, .gray.opacity(0.6)] : [Color.cyan, Color.mint],
                            startPoint: .bottom,
                            endPoint: .top
                        )
                    )
                    .frame(width: 2.2, height: 3.5 + CGFloat(normalized) * 9.5)
            }
        }
    }
}
