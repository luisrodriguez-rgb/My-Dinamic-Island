import AppKit
import CoreAudio
import Darwin
import Foundation

/// Canonical representation of an external process or application registered with CoreAudio HAL.
public struct DiscoveredAudioProcess: Identifiable, Hashable, Sendable {
    public let id: String
    public let pid: pid_t
    public let processObjectIDs: [AudioObjectID]
    public let name: String
    public let bundleIdentifier: String?
    public let isRunningOutput: Bool

    public init(
        id: String,
        pid: pid_t,
        processObjectIDs: [AudioObjectID],
        name: String,
        bundleIdentifier: String?,
        isRunningOutput: Bool
    ) {
        self.id = id
        self.pid = pid
        self.processObjectIDs = processObjectIDs
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.isRunningOutput = isRunningOutput
    }
}

/// Monitors CoreAudio HAL process objects (`kAudioHardwarePropertyProcessObjectList`),
/// groups helper processes under their owning parent application, and notifies on state changes.
final class ProcessMonitor: @unchecked Sendable {
    private static let maxParentWalkDepth = 16
    private static let reconciliationIntervalSeconds: TimeInterval = 2.0
    private static let launcherBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "org.alacritty",
        "com.apple.dt.Xcode",
        "com.microsoft.VSCode"
    ]

    private let queue = DispatchQueue(label: "com.mysound.audio.processMonitor", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let selfPID = ProcessInfo.processInfo.processIdentifier
    private let onUpdate: @Sendable ([DiscoveredAudioProcess]) -> Void

    private var isRunning = false
    private var processListListener: AudioObjectPropertyListenerBlock?
    private var perProcessListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var reconcileTimer: DispatchSourceTimer?
    private var lastSnapshot: [DiscoveredAudioProcess]?

    init(onUpdate: @escaping @Sendable ([DiscoveredAudioProcess]) -> Void) {
        self.onUpdate = onUpdate
        self.queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stop()
    }

    func start() throws {
        try CoreAudioHelpers.syncOnQueue(queue, key: queueKey) {
            guard !isRunning else { return }

            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.refreshLocked(forceEmit: false)
            }
            var address = CoreAudioHelpers.propertyAddress(
                selector: kAudioHardwarePropertyProcessObjectList
            )
            let status = AudioObjectAddPropertyListenerBlock(
                CoreAudioHelpers.systemObjectID,
                &address,
                queue,
                listener
            )
            guard status == noErr else {
                throw CoreAudioError.osStatus(
                    status,
                    operation: "AudioObjectAddPropertyListenerBlock(kAudioHardwarePropertyProcessObjectList)"
                )
            }
            processListListener = listener

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(
                deadline: .now() + Self.reconciliationIntervalSeconds,
                repeating: Self.reconciliationIntervalSeconds,
                leeway: .milliseconds(250)
            )
            timer.setEventHandler { [weak self] in
                self?.refreshLocked(forceEmit: false)
            }
            timer.resume()
            reconcileTimer = timer
            isRunning = true

            refreshLocked(forceEmit: true)
        }
    }

    func stop() {
        CoreAudioHelpers.syncOnQueue(queue, key: queueKey) {
            reconcileTimer?.cancel()
            reconcileTimer = nil

            if let listener = processListListener {
                var address = CoreAudioHelpers.propertyAddress(
                    selector: kAudioHardwarePropertyProcessObjectList
                )
                _ = AudioObjectRemovePropertyListenerBlock(
                    CoreAudioHelpers.systemObjectID,
                    &address,
                    queue,
                    listener
                )
                processListListener = nil
            }

            for (objectID, listener) in perProcessListeners {
                removeRunningOutputListener(for: objectID, listener: listener)
            }
            perProcessListeners.removeAll()
            lastSnapshot = nil
            isRunning = false
        }
    }

    func refreshNow() {
        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.refreshLocked(forceEmit: true)
        }
    }

    // MARK: - Queue-Confined Discovery

    private func refreshLocked(forceEmit: Bool) {
        guard isRunning else { return }
        let objectIDs = (try? CoreAudioHelpers.processObjectList()) ?? []

        struct ProcessEntry {
            let objectID: AudioObjectID
            let pid: pid_t
            let bundleID: String?
            let isRunningOutput: Bool
        }

        var entries: [ProcessEntry] = []
        var activeObjectIDs = Set<AudioObjectID>()

        for objectID in objectIDs where objectID != CoreAudioHelpers.unknownObjectID {
            guard let pid = try? CoreAudioHelpers.getPropertyData(
                objectID,
                address: CoreAudioHelpers.propertyAddress(selector: kAudioProcessPropertyPID),
                as: pid_t.self
            ), pid > 0, pid != selfPID else {
                continue
            }

            activeObjectIDs.insert(objectID)

            let caBundleID = nonEmpty(
                try? CoreAudioHelpers.getPropertyString(
                    objectID,
                    address: CoreAudioHelpers.propertyAddress(selector: kAudioProcessPropertyBundleID)
                )
            )

            let runningOutputRaw = (try? CoreAudioHelpers.getPropertyData(
                objectID,
                address: CoreAudioHelpers.propertyAddress(selector: kAudioProcessPropertyIsRunningOutput),
                as: UInt32.self
            )) ?? 0

            entries.append(
                ProcessEntry(
                    objectID: objectID,
                    pid: pid,
                    bundleID: caBundleID,
                    isRunningOutput: runningOutputRaw != 0
                )
            )
        }

        reconcilePerProcessListenersLocked(activeObjectIDs: activeObjectIDs)

        struct GroupAccumulator {
            let id: String
            let pid: pid_t
            let name: String
            let bundleIdentifier: String?
            var objectIDs: Set<AudioObjectID>
            var isRunningOutput: Bool
        }

        var grouped: [String: GroupAccumulator] = [:]

        for entry in entries {
            let resolved = resolveCanonicalApplication(
                forPID: entry.pid,
                coreAudioBundleID: entry.bundleID
            )

            if var existing = grouped[resolved.id] {
                existing.objectIDs.insert(entry.objectID)
                existing.isRunningOutput = existing.isRunningOutput || entry.isRunningOutput
                grouped[resolved.id] = existing
            } else {
                grouped[resolved.id] = GroupAccumulator(
                    id: resolved.id,
                    pid: resolved.pid,
                    name: resolved.name,
                    bundleIdentifier: resolved.bundleIdentifier,
                    objectIDs: [entry.objectID],
                    isRunningOutput: entry.isRunningOutput
                )
            }
        }

        let processes = grouped.values
            .map { group in
                DiscoveredAudioProcess(
                    id: group.id,
                    pid: group.pid,
                    processObjectIDs: group.objectIDs.sorted(),
                    name: group.name,
                    bundleIdentifier: group.bundleIdentifier,
                    isRunningOutput: group.isRunningOutput
                )
            }
            .sorted { lhs, rhs in
                if lhs.isRunningOutput != rhs.isRunningOutput {
                    return lhs.isRunningOutput && !rhs.isRunningOutput
                }
                let comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                if comparison != .orderedSame {
                    return comparison == .orderedAscending
                }
                return lhs.id < rhs.id
            }

        if forceEmit || processes != lastSnapshot {
            lastSnapshot = processes
            onUpdate(processes)
        }
    }

    private func reconcilePerProcessListenersLocked(activeObjectIDs: Set<AudioObjectID>) {
        let staleObjectIDs = perProcessListeners.keys.filter { !activeObjectIDs.contains($0) }
        for staleID in staleObjectIDs {
            if let listener = perProcessListeners.removeValue(forKey: staleID) {
                removeRunningOutputListener(for: staleID, listener: listener)
            }
        }

        for objectID in activeObjectIDs where perProcessListeners[objectID] == nil {
            let address = CoreAudioHelpers.propertyAddress(selector: kAudioProcessPropertyIsRunningOutput)
            guard CoreAudioHelpers.hasProperty(objectID, address: address) else { continue }

            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.refreshLocked(forceEmit: false)
            }
            var mutableAddress = address
            let status = AudioObjectAddPropertyListenerBlock(
                objectID,
                &mutableAddress,
                queue,
                listener
            )
            if status == noErr {
                perProcessListeners[objectID] = listener
            }
        }
    }

    private func removeRunningOutputListener(
        for objectID: AudioObjectID,
        listener: @escaping AudioObjectPropertyListenerBlock
    ) {
        var address = CoreAudioHelpers.propertyAddress(selector: kAudioProcessPropertyIsRunningOutput)
        _ = AudioObjectRemovePropertyListenerBlock(
            objectID,
            &address,
            queue,
            listener
        )
    }

    // MARK: - Canonical Application & Helper Grouping

    private struct ResolvedApplication {
        let id: String
        let pid: pid_t
        let name: String
        let bundleIdentifier: String?
    }

    private func resolveCanonicalApplication(
        forPID pid: pid_t,
        coreAudioBundleID: String?
    ) -> ResolvedApplication {
        let leafApp = NSRunningApplication(processIdentifier: pid)
        if let leafApp, leafApp.activationPolicy == .regular {
            let bundleID = nonEmpty(leafApp.bundleIdentifier) ?? coreAudioBundleID
            let name = nonEmpty(leafApp.localizedName)
                ?? fallbackProcessName(forPID: pid, bundleID: bundleID)
            return ResolvedApplication(
                id: bundleID ?? "pid:\(pid)",
                pid: pid,
                name: name,
                bundleIdentifier: bundleID
            )
        }

        let leafExecPath = executablePath(for: pid)
        let leafBundleID = nonEmpty(leafApp?.bundleIdentifier) ?? coreAudioBundleID

        var rootPID = pid
        var chosenApp: NSRunningApplication? = leafApp
        var fallbackApp: NSRunningApplication? = leafApp
        var fallbackPID: pid_t = pid

        var currentPID = pid
        var visited: Set<pid_t> = [pid]

        for _ in 0..<Self.maxParentWalkDepth {
            guard let ppid = parentPID(of: currentPID),
                  ppid > 1,
                  visited.insert(ppid).inserted else {
                break
            }

            if let candidateApp = NSRunningApplication(processIdentifier: ppid) {
                if candidateApp.activationPolicy == .regular {
                    if shouldGroup(
                        leafApp: leafApp,
                        leafBundleID: leafBundleID,
                        leafExecPath: leafExecPath,
                        under: candidateApp
                    ) {
                        chosenApp = candidateApp
                        rootPID = ppid
                    }
                    break
                } else if fallbackApp == nil, candidateApp.bundleIdentifier != nil {
                    fallbackApp = candidateApp
                    fallbackPID = ppid
                }
            }

            currentPID = ppid
        }

        if chosenApp == nil || (chosenApp === leafApp && leafApp?.activationPolicy != .regular && fallbackApp !== leafApp) {
            if let fallbackApp,
               shouldGroup(
                   leafApp: leafApp,
                   leafBundleID: leafBundleID,
                   leafExecPath: leafExecPath,
                   under: fallbackApp
               ) {
                chosenApp = fallbackApp
                rootPID = fallbackPID
            }
        }

        let resolvedBundleID = nonEmpty(chosenApp?.bundleIdentifier) ?? coreAudioBundleID
        if chosenApp?.activationPolicy != .regular,
           Self.isWebKitAudioHelper(bundleID: resolvedBundleID ?? leafBundleID, executablePath: leafExecPath) {
            let safariBundleID = (leafExecPath?.contains("Safari Technology Preview") == true)
                ? "com.apple.SafariTechnologyPreview"
                : "com.apple.Safari"
            if let safariApp = NSRunningApplication.runningApplications(withBundleIdentifier: safariBundleID).first {
                return ResolvedApplication(
                    id: safariBundleID,
                    pid: safariApp.processIdentifier,
                    name: nonEmpty(safariApp.localizedName) ?? "Safari",
                    bundleIdentifier: safariBundleID
                )
            }
        }

        let canonicalID = resolvedBundleID ?? "pid:\(rootPID)"
        let resolvedName = nonEmpty(chosenApp?.localizedName)
            ?? fallbackProcessName(forPID: rootPID, bundleID: resolvedBundleID)

        return ResolvedApplication(
            id: canonicalID,
            pid: rootPID,
            name: resolvedName,
            bundleIdentifier: resolvedBundleID
        )
    }

    internal static func isWebKitAudioHelper(bundleID: String?, executablePath: String?) -> Bool {
        if let bundleID, bundleID.hasPrefix("com.apple.WebKit.") {
            return true
        }
        if let executablePath, executablePath.contains("WebKit.framework") {
            return true
        }
        return false
    }

    private func shouldGroup(
        leafApp: NSRunningApplication?,
        leafBundleID: String?,
        leafExecPath: String?,
        under candidateApp: NSRunningApplication
    ) -> Bool {
        if let bundlePath = candidateApp.bundleURL?.path,
           let leafExecPath,
           leafExecPath.hasPrefix(bundlePath + "/") {
            return true
        }

        if let parentBundleID = nonEmpty(candidateApp.bundleIdentifier),
           let leafBundleID,
           leafBundleID == parentBundleID || leafBundleID.hasPrefix(parentBundleID + ".") {
            return true
        }

        if let parentBundleID = nonEmpty(candidateApp.bundleIdentifier),
           Self.launcherBundleIDs.contains(parentBundleID) {
            // Do not merge standalone CLI tools (e.g. afplay, mpv) launched from a shell into Terminal/IDE.
            return false
        }

        return leafApp == nil || leafApp?.activationPolicy != .regular
    }

    private func parentPID(of pid: pid_t) -> pid_t? {
        guard let info = bsdInfo(for: pid) else { return nil }
        return pid_t(info.pbi_ppid)
    }

    private func bsdInfo(for pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let bytesRead = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard bytesRead == size else { return nil }
        return info
    }

    private func executablePath(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return nil }
            return nonEmpty(String(cString: base))
        }
    }

    private func fallbackProcessName(forPID pid: pid_t, bundleID: String?) -> String {
        if let info = bsdInfo(for: pid) {
            if let pbiName = decodeFixedCString(info.pbi_name) {
                return pbiName
            }
            if let pbiComm = decodeFixedCString(info.pbi_comm) {
                return pbiComm
            }
        }

        if let execPath = executablePath(for: pid) {
            let last = (execPath as NSString).lastPathComponent
            if !last.isEmpty { return last }
        }

        if let bundleID, let lastSegment = bundleID.split(separator: ".").last, !lastSegment.isEmpty {
            return String(lastSegment)
        }

        return "Process \(pid)"
    }

    private func decodeFixedCString<T>(_ tuple: T) -> String? {
        withUnsafeBytes(of: tuple) { rawBuffer in
            let bytes = rawBuffer.prefix(while: { $0 != 0 })
            guard !bytes.isEmpty else { return nil }
            return nonEmpty(String(decoding: bytes, as: UTF8.self))
        }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
