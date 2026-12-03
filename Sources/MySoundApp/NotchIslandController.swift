import AppKit
import Observation
import SwiftUI
import UI

/// Borderless floating panel for the Dynamic Island anchored to the MacBook notch.
@MainActor
private final class NotchIslandPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onMouseDownInside: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            onMouseDownInside?()
        }
        super.sendEvent(event)
    }
}

/// Hosts the SwiftUI island view while tracking hover enter/exit events only across the visible island surface.
@MainActor
private final class IslandTrackingContainerView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var visibleContentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) {
        didSet {
            updateTrackingAreas()
        }
    }
    private var trackingArea: NSTrackingArea?

    func visibleContentRect() -> NSRect {
        NSRect(
            x: visibleContentInsets.left,
            y: visibleContentInsets.bottom,
            width: max(0, bounds.width - visibleContentInsets.left - visibleContentInsets.right),
            height: max(0, bounds.height - visibleContentInsets.bottom - visibleContentInsets.top)
        )
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard visibleContentRect().contains(point) else {
            return nil
        }
        return super.hitTest(point)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: visibleContentRect(),
            options: [.mouseEnteredAndExited, .activeAlways],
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
    private let presentation = IslandPresentationState()
    private var panel: NotchIslandPanel?
    private var containerView: IslandTrackingContainerView?
    private var hostingView: NSHostingView<NotchIslandView>?

    private var isExpanded = false
    private var isPinned = false
    private var anchoredScreen: NSScreen?
    private var hoverExpandTask: Task<Void, Never>?
    private var hoverCollapseTask: Task<Void, Never>?
    private var collapseShrinkTask: Task<Void, Never>?
    private var wingShrinkTask: Task<Void, Never>?
    private var lastCollapsedAudioActive = false
    private var animationGeneration: UInt64 = 0
    private var observationActive = false
    private var observationGeneration: UInt64 = 0

    init(viewModel: MixerViewModel) {
        self.viewModel = viewModel
        super.init()
    }

    func start() {
        ensurePanel()
        startObservingViewModel()
        syncPresentationFrame(makeKey: false, animateMorph: false)
    }

    func stop() {
        observationActive = false
        observationGeneration &+= 1
        animationGeneration &+= 1
        hoverExpandTask?.cancel()
        hoverCollapseTask?.cancel()
        collapseShrinkTask?.cancel()
        wingShrinkTask?.cancel()
        anchoredScreen = nil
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
        collapseShrinkTask?.cancel()
        wingShrinkTask?.cancel()
        animationGeneration &+= 1
        let gen = animationGeneration

        if anchoredScreen == nil || !(NSScreen.screens.contains { $0 === anchoredScreen }) {
            anchoredScreen = resolvePreferredScreen()
        }
        isExpanded = true
        isPinned = pinned
        presentation.isHoveringNotch = false
        if pinned {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }

        // Phase 1: Expand NSPanel canvas immediately so SwiftUI spring morph never clips.
        ensurePanel()
        guard let panel, let metrics = currentNotchMetrics() else {
            return
        }
        let targetExpandedHeight = NotchIslandView.idealExpandedHeight(
            for: viewModel,
            notchHeight: metrics.notchSize.height,
            hasPhysicalNotch: metrics.hasPhysicalNotch
        )
        presentation.notchSize = metrics.notchSize
        presentation.hasPhysicalNotch = metrics.hasPhysicalNotch
        presentation.expandedHeight = targetExpandedHeight

        let canvasSize = CGSize(
            width: NotchIslandView.expandedWidth + (NotchIslandView.canvasHorizontalPadding * 2),
            height: targetExpandedHeight + NotchIslandView.canvasBottomPadding
        )
        let topOffset: CGFloat = metrics.hasPhysicalNotch ? 0 : 6
        let origin = NSPoint(
            x: round(metrics.screen.frame.midX - canvasSize.width / 2),
            y: round(metrics.screen.frame.maxY - canvasSize.height - topOffset)
        )
        panel.hasShadow = false
        panel.setFrame(NSRect(origin: origin, size: canvasSize), display: true, animate: false)
        containerView?.visibleContentInsets = NSEdgeInsets(
            top: 0,
            left: NotchIslandView.canvasHorizontalPadding,
            bottom: NotchIslandView.canvasBottomPadding,
            right: NotchIslandView.canvasHorizontalPadding
        )
        if pinned {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }

        // Phase 2: Trigger spring expansion inside persistent SwiftUI tree on next tick.
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.animationGeneration == gen, self.isExpanded else { return }
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                self.presentation.isExpanded = true
            }
        }
    }

    func collapse() {
        hoverExpandTask?.cancel()
        hoverCollapseTask?.cancel()
        collapseShrinkTask?.cancel()
        wingShrinkTask?.cancel()
        animationGeneration &+= 1
        let gen = animationGeneration

        isExpanded = false
        isPinned = false
        presentation.isHoveringNotch = false
        anchoredScreen = nil

        withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
            presentation.isExpanded = false
        }

        collapseShrinkTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(340))
            guard !Task.isCancelled,
                  let self,
                  self.animationGeneration == gen,
                  !self.isExpanded else { return }
            self.collapseShrinkTask = nil
            self.syncPresentationFrame(makeKey: false, animateMorph: false)
        }
    }

    private func promoteToPinnedIfHoverExpanded() {
        guard isExpanded, !isPinned else { return }
        hoverExpandTask?.cancel()
        hoverCollapseTask?.cancel()
        isPinned = true
        Task { @MainActor [weak self] in
            guard let self, self.isExpanded, self.isPinned else { return }
            NSApplication.shared.activate(ignoringOtherApps: true)
            self.panel?.makeKeyAndOrderFront(nil)
        }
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
        observationGeneration &+= 1
        scheduleNextObservationTick(generation: observationGeneration)
    }

    private func scheduleNextObservationTick(generation: UInt64) {
        guard observationActive, generation == observationGeneration else { return }
        withObservationTracking {
            _ = viewModel.apps
            _ = viewModel.tabs
            _ = viewModel.permissionStatus
            _ = viewModel.startupError
            _ = viewModel.bridgeState
            _ = viewModel.safariStatus
            _ = viewModel.selectedMediaTabID
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationActive, generation == self.observationGeneration else { return }
                self.syncPresentationFrame(makeKey: false, animateMorph: true)
                self.scheduleNextObservationTick(generation: generation)
            }
        }
    }

    private func ensurePanel() {
        guard panel == nil, let metrics = currentNotchMetrics() else { return }

        presentation.notchSize = metrics.notchSize
        presentation.hasPhysicalNotch = metrics.hasPhysicalNotch
        presentation.expandedHeight = NotchIslandView.idealExpandedHeight(
            for: viewModel,
            notchHeight: metrics.notchSize.height,
            hasPhysicalNotch: metrics.hasPhysicalNotch
        )

        let rootView = NotchIslandView(
            viewModel: viewModel,
            presentation: presentation,
            onExpand: { [weak self] in
                self?.expand(pinned: true)
            },
            onCollapse: { [weak self] in
                self?.collapse()
            }
        )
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
        panel.hasShadow = false
        panel.delegate = self
        panel.contentView = container
        panel.onEscape = { [weak self] in
            self?.collapse()
        }
        panel.onMouseDownInside = { [weak self] in
            self?.promoteToPinnedIfHoverExpanded()
        }

        self.panel = panel
        self.containerView = container
        self.hostingView = hosting
    }

    private func syncPresentationFrame(makeKey: Bool, animateMorph: Bool) {
        ensurePanel()
        guard let panel, let metrics = currentNotchMetrics() else {
            panel?.orderOut(nil)
            return
        }
        if collapseShrinkTask != nil && !isExpanded {
            return
        }

        presentation.notchSize = metrics.notchSize
        presentation.hasPhysicalNotch = metrics.hasPhysicalNotch

        let canvasSize: CGSize
        let contentInsets: NSEdgeInsets
        if isExpanded {
            let nextHeight = NotchIslandView.idealExpandedHeight(
                for: viewModel,
                notchHeight: metrics.notchSize.height,
                hasPhysicalNotch: metrics.hasPhysicalNotch
            )
            if animateMorph {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                    presentation.expandedHeight = nextHeight
                }
            } else {
                presentation.expandedHeight = nextHeight
            }
            canvasSize = CGSize(
                width: NotchIslandView.expandedWidth + (NotchIslandView.canvasHorizontalPadding * 2),
                height: nextHeight + NotchIslandView.canvasBottomPadding
            )
            contentInsets = NSEdgeInsets(
                top: 0,
                left: NotchIslandView.canvasHorizontalPadding,
                bottom: NotchIslandView.canvasBottomPadding,
                right: NotchIslandView.canvasHorizontalPadding
            )
        } else {
            let activeAudio = viewModel.hasActiveAudio
            if animateMorph && lastCollapsedAudioActive && !activeAudio {
                // Delay shrinking NSPanel slightly so collapsed wing retraction spring does not clip.
                lastCollapsedAudioActive = false
                wingShrinkTask?.cancel()
                wingShrinkTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(340))
                    guard !Task.isCancelled, let self, !self.isExpanded, !self.viewModel.hasActiveAudio else { return }
                    self.syncPresentationFrame(makeKey: false, animateMorph: false)
                }
                return
            }
            lastCollapsedAudioActive = activeAudio
            if activeAudio {
                wingShrinkTask?.cancel()
            }

            let width = NotchIslandView.collapsedWidth(
                notchSize: metrics.notchSize,
                hasActiveAudio: activeAudio
            )
            let extraShadowPad: CGFloat = activeAudio ? 16 : 0
            let extraBottomPad: CGFloat = activeAudio ? 10 : 0
            canvasSize = CGSize(
                width: width + extraShadowPad,
                height: metrics.notchSize.height + extraBottomPad
            )
            contentInsets = NSEdgeInsets(
                top: 0,
                left: extraShadowPad / 2,
                bottom: extraBottomPad,
                right: extraShadowPad / 2
            )
        }

        let topOffset: CGFloat = metrics.hasPhysicalNotch ? 0 : 6
        let origin = NSPoint(
            x: round(metrics.screen.frame.midX - canvasSize.width / 2),
            y: round(metrics.screen.frame.maxY - canvasSize.height - topOffset)
        )
        panel.hasShadow = false
        panel.setFrame(NSRect(origin: origin, size: canvasSize), display: true, animate: false)
        containerView?.visibleContentInsets = contentInsets
        if makeKey {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    private func visibleIslandFrameInScreen() -> NSRect? {
        guard let metrics = currentNotchMetrics() else { return nil }
        let size: CGSize
        if isExpanded {
            size = CGSize(width: NotchIslandView.expandedWidth, height: presentation.expandedHeight)
        } else {
            size = CGSize(
                width: NotchIslandView.collapsedWidth(
                    notchSize: metrics.notchSize,
                    hasActiveAudio: viewModel.hasActiveAudio
                ),
                height: metrics.notchSize.height
            )
        }
        let topOffset: CGFloat = metrics.hasPhysicalNotch ? 0 : 6
        let origin = NSPoint(
            x: round(metrics.screen.frame.midX - size.width / 2),
            y: round(metrics.screen.frame.maxY - size.height - topOffset)
        )
        return NSRect(origin: origin, size: size)
    }

    private func handleHoverChange(_ hovering: Bool) {
        hoverExpandTask?.cancel()
        hoverCollapseTask?.cancel()

        if !isExpanded {
            withAnimation(.easeOut(duration: 0.16)) {
                presentation.isHoveringNotch = hovering
            }
        }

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
                while let self,
                      !Task.isCancelled,
                      self.isExpanded,
                      !self.isPinned,
                      NSEvent.pressedMouseButtons != 0 {
                    try? await Task.sleep(for: .milliseconds(80))
                }
                guard !Task.isCancelled, let self, self.isExpanded, !self.isPinned else { return }
                if let visibleFrame = self.visibleIslandFrameInScreen(),
                   visibleFrame.insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation) {
                    return
                }
                self.collapse()
            }
        }
    }

    private func hasPhysicalNotch(_ screen: NSScreen) -> Bool {
        guard let leftArea = screen.auxiliaryTopLeftArea,
              let rightArea = screen.auxiliaryTopRightArea else {
            return false
        }
        return rightArea.minX > leftArea.maxX
    }

    private func resolvePreferredScreen() -> NSScreen? {
        let mousePoint = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mousePoint) })
            ?? NSScreen.screens.first(where: { hasPhysicalNotch($0) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func currentNotchMetrics() -> NotchMetrics? {
        let screen: NSScreen?
        if isExpanded,
           let anchored = anchoredScreen,
           NSScreen.screens.contains(where: { $0 === anchored }) {
            screen = anchored
        } else {
            screen = resolvePreferredScreen()
        }

        guard let screen else {
            return nil
        }

        if let leftArea = screen.auxiliaryTopLeftArea,
           let rightArea = screen.auxiliaryTopRightArea,
           rightArea.minX > leftArea.maxX {
            let notchWidth = max(140, round(rightArea.minX - leftArea.maxX))
            let notchHeight = max(28, round(screen.frame.maxY - leftArea.minY))
            return NotchMetrics(
                screen: screen,
                notchSize: CGSize(width: notchWidth, height: notchHeight),
                hasPhysicalNotch: true
            )
        }

        return NotchMetrics(
            screen: screen,
            notchSize: CGSize(width: 164, height: 28),
            hasPhysicalNotch: false
        )
    }
}
