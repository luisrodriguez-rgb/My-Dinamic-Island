import AppKit
import Observation
import SwiftUI
import UI

/// Borderless floating panel for the Dynamic Island anchored to the MacBook notch.
@MainActor
private final class NotchIslandPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

/// Hosts the SwiftUI island view while tracking hover enter/exit events across the island area.
@MainActor
private final class IslandTrackingContainerView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }
}

/// Manages the Dynamic Island `NSPanel` anchored to the MacBook notch (or top-center pill on
/// non-notched displays) across all Spaces and full-screen windows.
@MainActor
final class NotchIslandController: NSObject, NSWindowDelegate {
    private struct NotchMetrics {
        let screen: NSScreen
        let notchSize: CGSize
        let hasPhysicalNotch: Bool
    }

    private let viewModel: MixerViewModel
    private var panel: NotchIslandPanel?
    private var containerView: IslandTrackingContainerView?
    private var hostingView: NSHostingView<NotchIslandView>?

    private var isExpanded = false
    private var isPinned = false
    private var hoverExpandTask: Task<Void, Never>?
    private var hoverCollapseTask: Task<Void, Never>?
    private var observationActive = false

    init(viewModel: MixerViewModel) {
        self.viewModel = viewModel
        super.init()
    }

    func start() {
        ensurePanel()
        startObservingViewModel()
        updatePresentation(makeKey: false)
    }

    func stop() {
        observationActive = false
        hoverExpandTask?.cancel()
        hoverCollapseTask?.cancel()
        panel?.orderOut(nil)
    }

    func togglePinned() {
        if isExpanded {
            collapse()
        } else {
            expand(pinned: true)
        }
    }

    func expand(pinned: Bool) {
        hoverExpandTask?.cancel()
        hoverCollapseTask?.cancel()
        isExpanded = true
        isPinned = pinned
        if pinned {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        updatePresentation(makeKey: pinned)
    }

    func collapse() {
        hoverExpandTask?.cancel()
        hoverCollapseTask?.cancel()
        isExpanded = false
        isPinned = false
        updatePresentation(makeKey: false)
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win === panel else { return }
        if isExpanded && isPinned {
            collapse()
        }
    }

    // MARK: - Observation & Layout

    private func startObservingViewModel() {
        guard !observationActive else { return }
        observationActive = true
        scheduleNextObservationTick()
    }

    private func scheduleNextObservationTick() {
        guard observationActive else { return }
        withObservationTracking {
            _ = viewModel.apps
            _ = viewModel.tabs
            _ = viewModel.permissionStatus
            _ = viewModel.startupError
            _ = viewModel.bridgeState
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationActive else { return }
                self.updatePresentation(makeKey: false)
                self.scheduleNextObservationTick()
            }
        }
    }

    private func ensurePanel() {
        guard panel == nil else { return }

        let metrics = currentNotchMetrics()
        let rootView = makeIslandView(metrics: metrics)
        let hosting = NSHostingView(rootView: rootView)
        hosting.translatesAutoresizingMaskIntoConstraints = false

        let container = IslandTrackingContainerView(frame: NSRect(x: 0, y: 0, width: 200, height: 32))
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        container.onHoverChanged = { [weak self] hovering in
            self?.handleHoverChange(hovering)
        }

        let panel = NotchIslandPanel(
            contentRect: NSRect(x: 0, y: 0, width: metrics.notchSize.width, height: metrics.notchSize.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar + 1
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.delegate = self
        panel.contentView = container
        panel.onEscape = { [weak self] in
            self?.collapse()
        }

        self.panel = panel
        self.containerView = container
        self.hostingView = hosting
    }

    private func updatePresentation(makeKey: Bool) {
        ensurePanel()
        guard let panel, let hosting = hostingView else { return }

        let metrics = currentNotchMetrics()
        hosting.rootView = makeIslandView(metrics: metrics)

        let targetSize: CGSize
        if isExpanded {
            let fitted = hosting.fittingSize
            let clampedHeight = min(560, max(300, fitted.height))
            targetSize = CGSize(width: NotchIslandView.expandedWidth, height: clampedHeight)
        } else {
            let width = viewModel.hasActiveAudio
                ? metrics.notchSize.width + (NotchIslandView.collapsedWingWidth * 2)
                : metrics.notchSize.width
            targetSize = CGSize(width: width, height: metrics.notchSize.height)
        }

        let topOffset: CGFloat = metrics.hasPhysicalNotch ? 0 : 6
        let origin = NSPoint(
            x: round(metrics.screen.frame.midX - targetSize.width / 2),
            y: round(metrics.screen.frame.maxY - targetSize.height - topOffset)
        )
        let targetFrame = NSRect(origin: origin, size: targetSize)

        panel.hasShadow = isExpanded || !metrics.hasPhysicalNotch || viewModel.hasActiveAudio
        panel.setFrame(targetFrame, display: true, animate: false)
        if makeKey {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    private func handleHoverChange(_ hovering: Bool) {
        hoverExpandTask?.cancel()
        hoverCollapseTask?.cancel()

        if hovering {
            guard !isExpanded else { return }
            hoverExpandTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, let self, !self.isExpanded else { return }
                self.expand(pinned: false)
            }
        } else {
            guard isExpanded, !isPinned else { return }
            hoverCollapseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(380))
                guard !Task.isCancelled, let self, self.isExpanded, !self.isPinned else { return }
                self.collapse()
            }
        }
    }

    private func makeIslandView(metrics: NotchMetrics) -> NotchIslandView {
        NotchIslandView(
            viewModel: viewModel,
            isExpanded: isExpanded,
            notchSize: metrics.notchSize,
            hasPhysicalNotch: metrics.hasPhysicalNotch,
            onExpand: { [weak self] in
                self?.expand(pinned: true)
            },
            onCollapse: { [weak self] in
                self?.collapse()
            }
        )
    }

    private func currentNotchMetrics() -> NotchMetrics {
        let mousePoint = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mousePoint) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let screen else {
            return NotchMetrics(
                screen: NSScreen.screens[0],
                notchSize: CGSize(width: 184, height: 32),
                hasPhysicalNotch: false
            )
        }

        if let leftArea = screen.auxiliaryTopLeftArea,
           let rightArea = screen.auxiliaryTopRightArea,
           rightArea.minX > leftArea.maxX {
            let notchWidth = max(160, (rightArea.minX - leftArea.maxX) + 12)
            let notchHeight = max(28, screen.frame.maxY - leftArea.minY)
            return NotchMetrics(
                screen: screen,
                notchSize: CGSize(width: notchWidth, height: notchHeight),
                hasPhysicalNotch: true
            )
        }

        return NotchMetrics(
            screen: screen,
            notchSize: CGSize(width: 176, height: 28),
            hasPhysicalNotch: false
        )
    }
}
