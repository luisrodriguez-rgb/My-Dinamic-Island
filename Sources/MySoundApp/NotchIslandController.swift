import AppKit
import CoreGraphics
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
            if !Self.insetsEqual(oldValue, visibleContentInsets) {
                updateTrackingAreas()
            }
        }
    }
    var trackingInsetXY: CGSize = .zero {
        didSet {
            if abs(oldValue.width - trackingInsetXY.width) > 0.25 ||
                abs(oldValue.height - trackingInsetXY.height) > 0.25 {
                updateTrackingAreas()
            }
        }
    }
    private var trackingArea: NSTrackingArea?

    private static func insetsEqual(_ lhs: NSEdgeInsets, _ rhs: NSEdgeInsets) -> Bool {
        abs(lhs.top - rhs.top) < 0.5 &&
        abs(lhs.left - rhs.left) < 0.5 &&
        abs(lhs.bottom - rhs.bottom) < 0.5 &&
        abs(lhs.right - rhs.right) < 0.5
    }

    func visibleContentRect() -> NSRect {
        NSRect(
            x: visibleContentInsets.left,
            y: visibleContentInsets.bottom,
            width: max(0, bounds.width - visibleContentInsets.left - visibleContentInsets.right),
            height: max(0, bounds.height - visibleContentInsets.bottom - visibleContentInsets.top)
        )
    }

    private func trackingRect() -> NSRect {
        let base = visibleContentRect()
        let dx = min(trackingInsetXY.width, max(0, (base.width - 20) / 2))
        let dy = min(trackingInsetXY.height, max(0, (base.height - 10) / 2))
        return base.insetBy(dx: dx, dy: dy)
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
            rect: trackingRect(),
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
    private struct NotchMetrics: Equatable {
        let displayID: CGDirectDisplayID
        let screenFrame: CGRect
        let notchSize: CGSize
        let hasPhysicalNotch: Bool
    }

    private struct AppliedLayoutSignature: Equatable {
        let frame: NSRect
        let insets: NSEdgeInsets
        let trackingInset: CGSize
        let isExpanded: Bool
        let activeAudio: Bool
        let hasPhysicalNotch: Bool
        let notchSize: CGSize
        let expandedHeight: CGFloat

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.frame.equalTo(rhs.frame) &&
            abs(lhs.insets.top - rhs.insets.top) < 0.5 &&
            abs(lhs.insets.left - rhs.insets.left) < 0.5 &&
            abs(lhs.insets.bottom - rhs.insets.bottom) < 0.5 &&
            abs(lhs.insets.right - rhs.insets.right) < 0.5 &&
            lhs.trackingInset == rhs.trackingInset &&
            lhs.isExpanded == rhs.isExpanded &&
            lhs.activeAudio == rhs.activeAudio &&
            lhs.hasPhysicalNotch == rhs.hasPhysicalNotch &&
            lhs.notchSize == rhs.notchSize &&
            abs(lhs.expandedHeight - rhs.expandedHeight) < 0.5
        }
    }

    private let viewModel: MixerViewModel
    private let presentation = IslandPresentationState()
    private var panel: NotchIslandPanel?
    private var containerView: IslandTrackingContainerView?
    private var hostingView: NSHostingView<NotchIslandView>?

    private var isExpanded = false
    private var isPinned = false
    private var anchoredScreen: NSScreen?
    private var cachedMetricsByDisplayID: [CGDirectDisplayID: NotchMetrics] = [:]
    private var lastAppliedLayout: AppliedLayoutSignature?
    private var suppressHoverExpandUntil: ContinuousClock.Instant = .now
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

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
        self.screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cachedMetricsByDisplayID.removeAll()
                self?.lastAppliedLayout = nil
                self?.syncPresentationFrame(makeKey: false, animateMorph: false)
            }
        }
    }

    deinit {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func start() {
        ensurePanel()
        startObservingViewModel()
        syncPresentationFrame(makeKey: false, forceOrderFront: true, animateMorph: false)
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
        lastAppliedLayout = nil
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
        guard let metrics = currentNotchMetrics(refreshCache: true) else { return }
        if !pinned && isMissionControlActive(on: metrics.screenFrame) {
            return
        }

        hoverExpandTask?.cancel()
        hoverCollapseTask?.cancel()
        collapseShrinkTask?.cancel()
        wingShrinkTask?.cancel()
        collapseShrinkTask = nil
        animationGeneration &+= 1
        let gen = animationGeneration

        if anchoredScreen == nil || !(NSScreen.screens.contains { $0 === anchoredScreen }) {
            anchoredScreen = resolvePreferredScreen()
        }
        isExpanded = true
        isPinned = pinned
        presentation.isHoveringNotch = false
        viewModel.refreshBridge()

        // Phase 1: Expand NSPanel canvas immediately so SwiftUI spring morph never clips.
        ensurePanel()
        guard let panel, let freshMetrics = currentNotchMetrics(refreshCache: true) else {
            return
        }
        let targetExpandedHeight = NotchIslandView.idealExpandedHeight(
            for: viewModel,
            notchHeight: freshMetrics.notchSize.height,
            hasPhysicalNotch: freshMetrics.hasPhysicalNotch
        )
        if presentation.notchSize != freshMetrics.notchSize {
            presentation.notchSize = freshMetrics.notchSize
        }
        if presentation.hasPhysicalNotch != freshMetrics.hasPhysicalNotch {
            presentation.hasPhysicalNotch = freshMetrics.hasPhysicalNotch
        }
        if abs(presentation.expandedHeight - targetExpandedHeight) >= 0.5 {
            presentation.expandedHeight = targetExpandedHeight
        }

        let canvasSize = CGSize(
            width: NotchIslandView.expandedWidth + (NotchIslandView.canvasHorizontalPadding * 2),
            height: targetExpandedHeight + NotchIslandView.canvasBottomPadding
        )
        let topOffset: CGFloat = freshMetrics.hasPhysicalNotch ? 0 : 6
        let origin = NSPoint(
            x: round(freshMetrics.screenFrame.midX - canvasSize.width / 2),
            y: round(freshMetrics.screenFrame.maxY - canvasSize.height - topOffset)
        )
        let targetFrame = NSRect(origin: origin, size: canvasSize)
        let expandedInsets = NSEdgeInsets(
            top: 0,
            left: NotchIslandView.canvasHorizontalPadding,
            bottom: NotchIslandView.canvasBottomPadding,
            right: NotchIslandView.canvasHorizontalPadding
        )
        let signature = AppliedLayoutSignature(
            frame: targetFrame,
            insets: expandedInsets,
            trackingInset: .zero,
            isExpanded: true,
            activeAudio: viewModel.hasActiveAudio,
            hasPhysicalNotch: freshMetrics.hasPhysicalNotch,
            notchSize: freshMetrics.notchSize,
            expandedHeight: targetExpandedHeight
        )
        if lastAppliedLayout != signature {
            panel.hasShadow = false
            panel.setFrame(targetFrame, display: true, animate: false)
            containerView?.trackingInsetXY = .zero
            containerView?.visibleContentInsets = expandedInsets
            lastAppliedLayout = signature
        }
        if pinned {
            panel.makeKeyAndOrderFront(nil)
        } else if !panel.isVisible {
            panel.orderFrontRegardless()
        }

        // Phase 2: Trigger spring expansion inside persistent SwiftUI tree on next tick.
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.animationGeneration == gen, self.isExpanded else { return }
            withAnimation(.spring(response: 0.40, dampingFraction: 0.80)) {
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

        let collapseMetrics = currentNotchMetrics()
        isExpanded = false
        isPinned = false
        presentation.isHoveringNotch = false
        suppressHoverExpandUntil = .now + .milliseconds(180)
        anchoredScreen = nil

        // Immediately confine tracking/hit-testing to the collapsed notch rect so cursor sweeps
        // across the closing canvas cannot re-trigger mouseEntered during the 340ms spring.
        if let panel, let containerView, let metrics = collapseMetrics {
            let activeAudio = viewModel.hasActiveAudio
            let collapsedW = NotchIslandView.collapsedWidth(
                notchSize: metrics.notchSize,
                hasActiveAudio: activeAudio
            )
            let collapsedH = metrics.notchSize.height
            let sideInset = max(0, (panel.frame.width - collapsedW) / 2)
            let bottomInset = max(0, panel.frame.height - collapsedH)
            containerView.trackingInsetXY = CGSize(width: 3, height: 2)
            containerView.visibleContentInsets = NSEdgeInsets(
                top: 0,
                left: sideInset,
                bottom: bottomInset,
                right: sideInset
            )
        }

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
            self.lastAppliedLayout = nil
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
            _ = viewModel.apps.count
            _ = viewModel.tabs.count
            _ = viewModel.mediaTabs.count
            _ = viewModel.hasActiveAudio
            _ = viewModel.primaryMediaTab?.id
            _ = viewModel.permissionStatus
            _ = viewModel.startupError
            _ = viewModel.safariStatus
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

    private func syncPresentationFrame(makeKey: Bool, forceOrderFront: Bool = false, animateMorph: Bool) {
        ensurePanel()
        guard let panel, let metrics = currentNotchMetrics() else {
            panel?.orderOut(nil)
            return
        }
        if collapseShrinkTask != nil && !isExpanded {
            return
        }

        if presentation.notchSize != metrics.notchSize {
            presentation.notchSize = metrics.notchSize
        }
        if presentation.hasPhysicalNotch != metrics.hasPhysicalNotch {
            presentation.hasPhysicalNotch = metrics.hasPhysicalNotch
        }

        let activeAudio = viewModel.hasActiveAudio
        let targetExpandedHeight: CGFloat
        let canvasSize: CGSize
        let contentInsets: NSEdgeInsets
        let trackingInset: CGSize

        if isExpanded {
            targetExpandedHeight = NotchIslandView.idealExpandedHeight(
                for: viewModel,
                notchHeight: metrics.notchSize.height,
                hasPhysicalNotch: metrics.hasPhysicalNotch
            )
            if abs(presentation.expandedHeight - targetExpandedHeight) >= 0.5 {
                if animateMorph {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                        presentation.expandedHeight = targetExpandedHeight
                    }
                } else {
                    presentation.expandedHeight = targetExpandedHeight
                }
            }
            canvasSize = CGSize(
                width: NotchIslandView.expandedWidth + (NotchIslandView.canvasHorizontalPadding * 2),
                height: targetExpandedHeight + NotchIslandView.canvasBottomPadding
            )
            contentInsets = NSEdgeInsets(
                top: 0,
                left: NotchIslandView.canvasHorizontalPadding,
                bottom: NotchIslandView.canvasBottomPadding,
                right: NotchIslandView.canvasHorizontalPadding
            )
            trackingInset = .zero
        } else {
            targetExpandedHeight = presentation.expandedHeight
            if animateMorph && lastCollapsedAudioActive && !activeAudio {
                // Delay shrinking NSPanel slightly so collapsed wing retraction spring does not clip.
                lastCollapsedAudioActive = false
                wingShrinkTask?.cancel()
                wingShrinkTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(340))
                    guard !Task.isCancelled, let self, !self.isExpanded, !self.viewModel.hasActiveAudio else { return }
                    self.lastAppliedLayout = nil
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
            canvasSize = CGSize(width: width, height: metrics.notchSize.height)
            contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
            trackingInset = CGSize(width: 3, height: 2)
        }

        let topOffset: CGFloat = metrics.hasPhysicalNotch ? 0 : 6
        let origin = NSPoint(
            x: round(metrics.screenFrame.midX - canvasSize.width / 2),
            y: round(metrics.screenFrame.maxY - canvasSize.height - topOffset)
        )
        let targetFrame = NSRect(origin: origin, size: canvasSize)
        let signature = AppliedLayoutSignature(
            frame: targetFrame,
            insets: contentInsets,
            trackingInset: trackingInset,
            isExpanded: isExpanded,
            activeAudio: activeAudio,
            hasPhysicalNotch: metrics.hasPhysicalNotch,
            notchSize: metrics.notchSize,
            expandedHeight: targetExpandedHeight
        )

        if lastAppliedLayout != signature {
            panel.hasShadow = false
            panel.setFrame(targetFrame, display: true, animate: false)
            containerView?.trackingInsetXY = trackingInset
            containerView?.visibleContentInsets = contentInsets
            lastAppliedLayout = signature
        }

        if makeKey {
            panel.makeKeyAndOrderFront(nil)
        } else if forceOrderFront || !panel.isVisible {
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
            x: round(metrics.screenFrame.midX - size.width / 2),
            y: round(metrics.screenFrame.maxY - size.height - topOffset)
        )
        return NSRect(origin: origin, size: size)
    }

    private func handleHoverChange(_ hovering: Bool) {
        hoverExpandTask?.cancel()
        hoverCollapseTask?.cancel()

        if hovering {
            guard !isExpanded else { return }
            guard ContinuousClock.now >= suppressHoverExpandUntil,
                  NSEvent.pressedMouseButtons == 0,
                  let metrics = currentNotchMetrics(),
                  !isMissionControlActive(on: metrics.screenFrame) else {
                return
            }

            withAnimation(.easeOut(duration: 0.16)) {
                presentation.isHoveringNotch = true
            }

            hoverExpandTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, let self, !self.isExpanded else { return }
                guard ContinuousClock.now >= self.suppressHoverExpandUntil,
                      NSEvent.pressedMouseButtons == 0,
                      let checkMetrics = self.currentNotchMetrics(),
                      !self.isMissionControlActive(on: checkMetrics.screenFrame),
                      let visibleFrame = self.visibleIslandFrameInScreen(),
                      visibleFrame.insetBy(dx: 2, dy: 1).contains(NSEvent.mouseLocation) else {
                    withAnimation(.easeOut(duration: 0.14)) {
                        self.presentation.isHoveringNotch = false
                    }
                    return
                }
                self.expand(pinned: false)
            }
        } else {
            if !isExpanded {
                // Releasing pointer exit on collapsed notch unlocks immediate hover re-open.
                suppressHoverExpandUntil = .now
                withAnimation(.easeOut(duration: 0.16)) {
                    presentation.isHoveringNotch = false
                }
                return
            }
            guard !isPinned else { return }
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

    private func isMissionControlActive(on screenFrame: CGRect) -> Bool {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? screenFrame.maxY
        let screenQuartzMinY = primaryMaxY - screenFrame.maxY

        for info in windowList {
            guard let owner = info[kCGWindowOwnerName as String] as? String,
                  owner == "Dock",
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer >= 18,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }
            // Match Mission Control's Spaces bar / Exposé overlay near the top of the screen
            // or full-screen Dock overlay without false-positives on the regular bottom Dock.
            let horizontallyOnScreen = bounds.midX >= screenFrame.minX && bounds.midX <= screenFrame.maxX
            guard horizontallyOnScreen, bounds.width >= screenFrame.width * 0.70 else {
                continue
            }
            let atTopStrip = bounds.minY <= screenQuartzMinY + 90 && bounds.height >= 70
            let coversMostOfScreen = bounds.height >= screenFrame.height * 0.50
            if atTopStrip || coversMostOfScreen {
                return true
            }
        }
        return false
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

    private func currentNotchMetrics(refreshCache: Bool = false) -> NotchMetrics? {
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

        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        if !refreshCache, let cached = cachedMetricsByDisplayID[displayID], cached.screenFrame.equalTo(screen.frame) {
            return cached
        }

        let metrics: NotchMetrics
        if let leftArea = screen.auxiliaryTopLeftArea,
           let rightArea = screen.auxiliaryTopRightArea,
           rightArea.minX > leftArea.maxX {
            let notchWidth = max(140, round(rightArea.minX - leftArea.maxX))
            let notchHeight = max(28, round(screen.frame.maxY - leftArea.minY))
            metrics = NotchMetrics(
                displayID: displayID,
                screenFrame: screen.frame,
                notchSize: CGSize(width: notchWidth, height: notchHeight),
                hasPhysicalNotch: true
            )
        } else {
            metrics = NotchMetrics(
                displayID: displayID,
                screenFrame: screen.frame,
                notchSize: CGSize(width: 164, height: 28),
                hasPhysicalNotch: false
            )
        }

        cachedMetricsByDisplayID[displayID] = metrics
        return metrics
    }
}
