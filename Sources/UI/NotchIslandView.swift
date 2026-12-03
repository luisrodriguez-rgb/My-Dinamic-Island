import AppKit
import MySoundCore
import Observation
import QuartzCore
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
    public static let collapsedWingWidth: CGFloat = 20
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
        let dividers: CGFloat = 2 + (mediaStripHeight > 0 ? 1 : 0) + (permissionBannerHeight > 0 ? 1 : 0) + (errorBannerHeight > 0 ? 1 : 0)
        return topClearance + headerHeight + permissionBannerHeight + errorBannerHeight + mediaStripHeight + dividers
    }

    public static func idealExpandedHeight(for viewModel: MixerViewModel, notchHeight: CGFloat, hasPhysicalNotch: Bool) -> CGFloat {
        let nonScrollHeight = nonScrollExpandedHeight(for: viewModel, notchHeight: notchHeight, hasPhysicalNotch: hasPhysicalNotch)
        let scrollHeight = idealScrollHeight(for: viewModel, notchHeight: notchHeight, hasPhysicalNotch: hasPhysicalNotch)
        return min(520, max(220, nonScrollHeight + scrollHeight))
    }

    public static func idealScrollHeight(for viewModel: MixerViewModel, notchHeight: CGFloat, hasPhysicalNotch: Bool) -> CGFloat {
        let nonScrollHeight = nonScrollExpandedHeight(for: viewModel, notchHeight: notchHeight, hasPhysicalNotch: hasPhysicalNotch)
        let maxBudget = min(310, max(72, 520 - nonScrollHeight))

        let safariBannerHeight: CGFloat = {
            switch viewModel.safariStatus {
            case .needsJavaScriptPermission, .needsAutomationPermission: return 62
            case .inactive, .connected: return 0
            }
        }()
        let appsBlock: CGFloat = 18 + (viewModel.apps.isEmpty ? 54 : CGFloat(viewModel.apps.count) * 46)
        let tabsRowsHeight: CGFloat = CGFloat(viewModel.tabs.count) * 46
        let tabsBlock: CGFloat = 18 + safariBannerHeight + (viewModel.tabs.isEmpty ? 54 : tabsRowsHeight)
        let total = appsBlock + tabsBlock + 26
        return min(maxBudget, max(72, total))
    }

    public var body: some View {
        let isExpanded = presentation.isExpanded
        let notchSize = presentation.notchSize
        let hasPhysicalNotch = presentation.hasPhysicalNotch
        let hasActiveAudio = viewModel.hasActiveAudio

        let collapsedTargetWidth = Self.collapsedWidth(
            notchSize: notchSize,
            hasActiveAudio: hasActiveAudio
        )
        let targetWidth: CGFloat = isExpanded ? Self.expandedWidth : collapsedTargetWidth
        let targetHeight: CGFloat = isExpanded ? presentation.expandedHeight : notchSize.height

        let islandShape = currentShape(isExpanded: isExpanded, hasPhysicalNotch: hasPhysicalNotch)
        let showGlassSurface = isExpanded || !hasPhysicalNotch || hasActiveAudio

        ZStack(alignment: .top) {
            Color.clear

            ZStack(alignment: .top) {
                collapsedContent(
                    notchSize: notchSize,
                    hasPhysicalNotch: hasPhysicalNotch,
                    showWings: hasActiveAudio
                )
                .frame(width: collapsedTargetWidth, height: notchSize.height)
                .opacity(isExpanded ? 0 : 1)
                .animation(.easeOut(duration: 0.08), value: isExpanded)
                .allowsHitTesting(!isExpanded)

                if isExpanded {
                    expandedContent(notchSize: notchSize, hasPhysicalNotch: hasPhysicalNotch)
                        .transition(
                            .asymmetric(
                                insertion: .opacity.combined(with: .scale(scale: 0.95, anchor: .top)),
                                removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .top))
                            )
                        )
                }
            }
            .frame(width: targetWidth, height: targetHeight, alignment: .top)
            .background {
                if isExpanded {
                    let obsidianBody = Color(red: 0.043, green: 0.047, blue: 0.063)
                    let topStop = max(0.08, min(0.24, notchSize.height / max(1, targetHeight)))
                    ZStack {
                        islandShape
                            .fill(
                                LinearGradient(
                                    stops: [
                                        .init(color: .black, location: 0),
                                        .init(color: .black, location: topStop),
                                        .init(color: obsidianBody, location: min(1.0, topStop + 0.18)),
                                        .init(color: obsidianBody, location: 1.0)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )

                        islandShape
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(hasPhysicalNotch ? 0.03 : 0.14),
                                        Color.white.opacity(0.11),
                                        Color.white.opacity(0.07)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.8
                            )
                    }
                } else if showGlassSurface {
                    ZStack {
                        islandShape
                            .fill(Color.black)

                        islandShape
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6)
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
                color: isExpanded ? Color.black.opacity(0.55) : .clear,
                radius: isExpanded ? 22 : 0,
                y: isExpanded ? 10 : 0
            )
            .animation(
                isExpanded ? nil : .spring(response: 0.34, dampingFraction: 0.84),
                value: hasActiveAudio
            )
            .animation(.easeOut(duration: 0.16), value: presentation.isHoveringNotch)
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
        .pointingHandCursor(enabled: !presentation.isExpanded)
        .onTapGesture {
            onExpand()
        }
        .help("Abrir My-Sound (⌃⌥M)")
    }

    @ViewBuilder
    private var collapsedLeftWing: some View {
        let wingShape = RoundedRectangle(cornerRadius: 4.5, style: .continuous)
        Group {
            if let mediaTab = viewModel.primaryMediaTab,
               let url = (mediaTab.artworkUrl ?? mediaTab.favIconUrl).flatMap(SafeFaviconValidator.sanitizedURL) {
                SafeFaviconImage(url: url) {
                    Image(systemName: "music.note")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.cyan)
                }
            } else if let appIcon = viewModel.primaryActiveAppIcon {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "waveform")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.cyan)
            }
        }
        .frame(width: 16, height: 16)
        .background(Color.white.opacity(0.06))
        .clipShape(wingShape)
        .overlay {
            wingShape
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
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
                LazyVStack(alignment: .leading, spacing: 6) {
                    sectionHeader(title: "Aplicaciones", count: viewModel.apps.count, systemImage: "macwindow")

                    if viewModel.apps.isEmpty {
                        emptyStateCard(
                            systemImage: "speaker.wave.2",
                            title: "Sin aplicaciones con audio activo",
                            subtitle: "Reproduce audio en Safari, Spotify o Zoom para ajustarlo aquí."
                        )
                    } else {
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

                    sectionHeader(title: "Pestañas del Navegador", count: viewModel.tabs.count, systemImage: "globe")
                        .padding(.top, 5)

                    SafariPermissionBanner(
                        safariStatus: viewModel.safariStatus,
                        onRetry: { viewModel.refresh() },
                        onOpenAutomationSettings: { viewModel.openAutomationPermissions() }
                    )

                    if viewModel.tabs.isEmpty {
                        emptyStateCard(
                            systemImage: "puzzlepiece.extension",
                            title: "Sin pestañas reproduciendo audio",
                            subtitle: "Controla volumen, pausa y ±10s en YouTube, Meet o cursos sin cambiar de escritorio."
                        )
                    } else {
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
                                onFocusTab: {
                                    viewModel.focusTab(tab: tab)
                                }
                            )
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 12)
            }
            .frame(
                minHeight: 72,
                maxHeight: Self.idealScrollHeight(
                    for: viewModel,
                    notchHeight: notchSize.height,
                    hasPhysicalNotch: hasPhysicalNotch
                )
            )
        }
        .frame(width: Self.expandedWidth)
        .background {
            // Keep global panel shortcuts active cleanly without cluttering the header or footer.
            HStack(spacing: 0) {
                Button("") {
                    if viewModel.hasControllableItems {
                        viewModel.resetAll()
                    }
                }
                .keyboardShortcut("0", modifiers: .command)

                Button("") {
                    viewModel.refresh()
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)
            }
            .opacity(0.001)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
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

            Menu {
                Button {
                    viewModel.resetAll()
                } label: {
                    Label("Restablecer todo (⌘0)", systemImage: "arrow.counterclockwise")
                }
                .disabled(!viewModel.hasControllableItems)

                Button {
                    viewModel.refresh()
                } label: {
                    Label("Actualizar canales (⌘R)", systemImage: "arrow.clockwise")
                }

                Divider()

                Button {
                    viewModel.openSystemAudioPermissions()
                } label: {
                    Label("Permisos de audio del sistema…", systemImage: "lock.shield")
                }

                Button {
                    viewModel.openAutomationPermissions()
                } label: {
                    Label("Permisos de automatización (Safari)…", systemImage: "safari")
                }

                Button {
                    viewModel.resetPinnedExtensions()
                } label: {
                    Label("Restablecer extensión vinculada", systemImage: "puzzlepiece.extension")
                }

                Divider()

                Button(role: .destructive) {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Label("Salir de My-Sound (⌘Q)", systemImage: "power")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6)
                            )
                    )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .pointingHandCursor()
            .help("Más opciones (Restablecer, Permisos, Salir)")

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
        resolveBridgeStatusAppearance(bridgeState: viewModel.bridgeState, safariStatus: viewModel.safariStatus)
    }

    // MARK: - Media Control Hero Strip

    private func mediaControlStrip(for tab: BrowserTab) -> some View {
        let artworkURL = (tab.artworkUrl ?? tab.favIconUrl).flatMap(SafeFaviconValidator.sanitizedURL)
        let title = (tab.mediaTitle?.isEmpty == false ? tab.mediaTitle : nil) ?? (tab.cleanTitle.isEmpty ? tab.title : tab.cleanTitle)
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

/// GPU-composited CoreAnimation 4-bar waveform visualizer (0% SwiftUI/app CPU usage)
/// that pauses automatically when muted, idle, or while displays sleep.
private struct EqualizerBarsView: NSViewRepresentable {
    let isAnimating: Bool
    let isMuted: Bool

    func makeNSView(context: Context) -> EqualizerBarsNSView {
        let view = EqualizerBarsNSView()
        view.update(isAnimating: isAnimating, isMuted: isMuted)
        return view
    }

    func updateNSView(_ nsView: EqualizerBarsNSView, context: Context) {
        nsView.update(isAnimating: isAnimating, isMuted: isMuted)
    }
}

@MainActor
private final class EqualizerBarsNSView: NSView {
    private static let barCount = 4
    private static let barWidth: CGFloat = 2.2
    private static let barSpacing: CGFloat = 2.0
    private static let barHeight: CGFloat = 12.0
    private static let animationKey = "mysound.eq.scaleY"
    private static let durations: [CFTimeInterval] = [0.46, 0.38, 0.52, 0.42]
    private static let beginOffsets: [CFTimeInterval] = [0.00, 0.14, 0.27, 0.09]
    private static let minScales: [CGFloat] = [0.30, 0.24, 0.34, 0.28]
    private static let maxScales: [CGFloat] = [0.92, 1.00, 0.84, 0.96]

    private var barLayers: [CAGradientLayer] = []
    private var desiredAnimating = false
    private var desiredMuted = false
    private var isScreenAsleep = false
    private nonisolated(unsafe) var sleepObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        setupLayers()
        registerSleepObservers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        setupLayers()
        registerSleepObservers()
    }

    deinit {
        let nc = NSWorkspace.shared.notificationCenter
        for token in sleepObservers {
            nc.removeObserver(token)
        }
        sleepObservers.removeAll()
    }

    override func layout() {
        super.layout()
        positionBarLayers()
    }

    func update(isAnimating: Bool, isMuted: Bool) {
        let changed = isAnimating != desiredAnimating || isMuted != desiredMuted
        desiredAnimating = isAnimating
        desiredMuted = isMuted
        if changed || barLayers.isEmpty {
            applyVisualState()
        }
    }

    private func setupLayers() {
        guard let root = layer, barLayers.isEmpty else { return }
        for _ in 0..<Self.barCount {
            let bar = CAGradientLayer()
            bar.cornerRadius = Self.barWidth / 2
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            bar.startPoint = CGPoint(x: 0.5, y: 0.0)
            bar.endPoint = CGPoint(x: 0.5, y: 1.0)
            root.addSublayer(bar)
            barLayers.append(bar)
        }
        positionBarLayers()
    }

    private func positionBarLayers() {
        let totalWidth = CGFloat(Self.barCount) * Self.barWidth + CGFloat(Self.barCount - 1) * Self.barSpacing
        let startX = (bounds.width - totalWidth) / 2
        let midY = bounds.height / 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, bar) in barLayers.enumerated() {
            let centerX = startX + CGFloat(idx) * (Self.barWidth + Self.barSpacing) + Self.barWidth / 2
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: Self.barHeight)
            bar.position = CGPoint(x: centerX, y: midY)
        }
        CATransaction.commit()
    }

    private func registerSleepObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let sleepToken = nc.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isScreenAsleep = true
                self?.applyVisualState()
            }
        }
        let wakeToken = nc.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isScreenAsleep = false
                self?.applyVisualState()
            }
        }
        sleepObservers = [sleepToken, wakeToken]
    }

    private func applyVisualState() {
        let colors: [CGColor] = desiredMuted
            ? [NSColor.systemGray.cgColor, NSColor.systemGray.withAlphaComponent(0.55).cgColor]
            : [NSColor.systemCyan.cgColor, NSColor.systemTeal.cgColor]

        let shouldAnimate = desiredAnimating && !desiredMuted && !isScreenAsleep

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, bar) in barLayers.enumerated() {
            bar.colors = colors
            if shouldAnimate {
                if bar.animation(forKey: Self.animationKey) == nil {
                    bar.transform = CATransform3DMakeScale(1, Self.minScales[idx], 1)
                    let anim = CABasicAnimation(keyPath: "transform.scale.y")
                    anim.fromValue = Self.minScales[idx]
                    anim.toValue = Self.maxScales[idx]
                    anim.duration = Self.durations[idx]
                    anim.autoreverses = true
                    anim.repeatCount = .infinity
                    anim.timeOffset = Self.beginOffsets[idx]
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    anim.isRemovedOnCompletion = false
                    bar.add(anim, forKey: Self.animationKey)
                }
            } else {
                bar.removeAnimation(forKey: Self.animationKey)
                bar.transform = CATransform3DMakeScale(1, 0.28, 1)
            }
        }
        CATransaction.commit()
    }
}
