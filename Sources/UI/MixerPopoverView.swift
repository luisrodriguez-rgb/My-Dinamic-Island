import AppKit
import MySoundCore
import SwiftUI

/// Main menu bar popover displaying macOS application and browser tab volume controls.
public struct MixerPopoverView: View {
    private let viewModel: MixerViewModel

    public init(viewModel: MixerViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar

            Divider()

            if case .possiblyDenied(let appName) = viewModel.permissionStatus {
                permissionWarningBanner(appName: appName)
                Divider()
            }

            if let startupError = viewModel.startupError {
                startupErrorBanner(message: startupError)
                Divider()
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    appsSection
                    tabsSection
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .frame(minHeight: 220, maxHeight: 420)

            Divider()

            footerBar
        }
        .frame(width: 396)
        .frame(maxHeight: 540)
        .background(
            LiquidGlassSurface(
                shape: RoundedRectangle(cornerRadius: 12, style: .continuous),
                material: .popover,
                tintOpacity: 0.40,
                borderOpacity: 0.5
            )
        )
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.accentColor.gradient)
                    )

                Text("My-Sound")
                    .font(.system(size: 13.5, weight: .semibold))
            }

            Spacer(minLength: 4)

            bridgeStatusPill

            HStack(spacing: 4) {
                Button {
                    viewModel.toggleMuteAll()
                } label: {
                    Image(systemName: viewModel.isAnyUnmuted ? "speaker.slash" : "speaker.wave.2")
                        .font(.system(size: 12, weight: .medium))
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
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(GlassIconButtonStyle(size: 24, cornerRadius: 7))
                .keyboardShortcut("r", modifiers: .command)
                .help("Actualizar canales (⌘R)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var bridgeStatusPill: some View {
        let info = bridgeStatusAppearance
        return HStack(spacing: 5) {
            Circle()
                .fill(info.dotColor)
                .frame(width: 6, height: 6)

            Text(info.label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            Capsule()
                .fill(Color.primary.opacity(0.06))
        )
        .help(info.helpText)
    }

    private var bridgeStatusAppearance: (label: String, dotColor: Color, helpText: String) {
        switch viewModel.bridgeState {
        case .listening(let port, let connectedClients) where connectedClients > 0:
            return (
                "Extensión conectada",
                .green,
                "Extensión conectada por WebSocket en 127.0.0.1:\(port) (\(connectedClients) cliente(s))."
            )
        case .listening(let port, _):
            return (
                "Esperando extensión",
                .orange,
                "Servidor WebSocket escuchando en ws://127.0.0.1:\(port)."
            )
        case .stopped:
            return (
                "Esperando extensión",
                .secondary,
                "El servidor WebSocket está detenido."
            )
        case .failed(let reason):
            return (
                "Error de puente",
                .red,
                reason
            )
        }
    }

    // MARK: - Banners

    private func permissionWarningBanner(appName: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 14))
                .foregroundStyle(.orange)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text("Permiso de captura de audio requerido")
                    .font(.system(size: 11.5, weight: .semibold))
                Text("Parece que macOS bloqueó la captura de audio para \(appName). Activa My-Sound en Ajustes del Sistema.")
                    .font(.system(size: 10.5))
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
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.11))
    }

    private func startupErrorBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.red)
                .padding(.top, 1)

            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.11))
    }

    // MARK: - Sections

    private var appsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            sectionHeader(
                title: "Aplicaciones",
                count: viewModel.apps.count,
                systemImage: "macwindow"
            )

            if viewModel.apps.isEmpty {
                emptyStateCard(
                    systemImage: "speaker.wave.2",
                    title: "Sin aplicaciones con audio activo",
                    subtitle: "Reproduce audio en Spotify, Zoom u otra app para controlar su volumen aquí."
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
        VStack(alignment: .leading, spacing: 7) {
            sectionHeader(
                title: "Pestañas del Navegador",
                count: viewModel.tabs.count,
                systemImage: "globe"
            )

            if viewModel.tabs.isEmpty {
                tabsEmptyState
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

    private var tabsEmptyState: some View {
        let stateSummary: (title: String, subtitle: String) = {
            switch viewModel.bridgeState {
            case .listening(_, let clients) where clients > 0:
                return (
                    "Sin pestañas reproduciendo audio",
                    "Abre un video o música en una pestaña del navegador para verla aquí."
                )
            case .listening(let port, _):
                return (
                    "Extensión no conectada",
                    "Asegúrate de tener la extensión My-Sound activa en tu navegador Chromium (127.0.0.1:\(port))."
                )
            case .stopped:
                return (
                    "Puente de navegador inactivo",
                    "Esperando conexión en 127.0.0.1:48921."
                )
            case .failed(let reason):
                return (
                    "No se pudo iniciar el puente",
                    reason
                )
            }
        }()

        return emptyStateCard(
            systemImage: "puzzlepiece.extension",
            title: stateSummary.title,
            subtitle: stateSummary.subtitle
        )
    }

    private func sectionHeader(title: String, count: Int, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)

            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            if count > 0 {
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
            }

            Spacer()
        }
    }

    private func emptyStateCard(systemImage: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)

                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button("Restablecer todo") {
                viewModel.resetAll()
            }
            .buttonStyle(GlassPillButtonStyle())
            .font(.system(size: 11, weight: .medium))
            .disabled(!viewModel.hasControllableItems)
            .keyboardShortcut("0", modifiers: .command)
            .help("Restablece el volumen al 100% en todas las apps y pestañas (⌘0)")

            Button("Permisos") {
                viewModel.openSystemAudioPermissions()
            }
            .buttonStyle(GlassPillButtonStyle())
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .help("Abrir Privacidad y Seguridad > Grabación de audio del sistema")

            Spacer()

            Button("Salir") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(GlassPillButtonStyle())
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .keyboardShortcut("q", modifiers: .command)
            .help("Cerrar My-Sound y liberar todos los taps de audio (⌘Q)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}
