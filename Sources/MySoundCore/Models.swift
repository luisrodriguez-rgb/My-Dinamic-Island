import Foundation

public enum GainLimits {
    public static let min: Float = 0.0
    public static let unity: Float = 1.0
    public static let max: Float = 2.0
    public static let maxMediaSeconds: Double = 31_536_000.0 // 365 days

    public static func clamp(_ value: Float) -> Float {
        guard value.isFinite else { return unity }
        return Swift.min(max, Swift.max(min, value))
    }

    public static func clampMediaSeconds(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return Swift.min(maxMediaSeconds, value)
    }
}

public struct AudioApp: Identifiable, Hashable, Sendable {
    public let id: String
    public let pid: pid_t
    public let processObjectIDs: [UInt32]
    public let name: String
    public let bundleIdentifier: String?
    public let isRunningOutput: Bool
    public var gain: Float
    public var isMuted: Bool
    public var isTapActive: Bool
    public var permissionWarning: Bool
    public var tapError: String?

    public init(
        id: String,
        pid: pid_t,
        processObjectIDs: [UInt32],
        name: String,
        bundleIdentifier: String?,
        isRunningOutput: Bool,
        gain: Float = GainLimits.unity,
        isMuted: Bool = false,
        isTapActive: Bool = false,
        permissionWarning: Bool = false,
        tapError: String? = nil
    ) {
        self.id = id
        self.pid = pid
        self.processObjectIDs = processObjectIDs
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.isRunningOutput = isRunningOutput
        self.gain = GainLimits.clamp(gain)
        self.isMuted = isMuted
        self.isTapActive = isTapActive
        self.permissionWarning = permissionWarning
        self.tapError = tapError
    }
}

public enum TabCaptureState: String, Codable, Sendable {
    case idle
    case active
    case needsActivation
    case error
}

public struct BrowserTab: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let clientId: String
    public let browserName: String
    public let tabId: Int
    public let windowId: Int?
    public let title: String
    public let url: String?
    public let favIconUrl: String?
    public let audible: Bool
    public var gain: Float
    public var isMuted: Bool
    public var captureState: TabCaptureState
    public var errorMessage: String?
    public var isPlaying: Bool?
    public var hasMedia: Bool?
    public var currentTime: Double?
    public var duration: Double?
    public var mediaTitle: String?
    public var mediaArtist: String?
    public var artworkUrl: String?

    public init(
        clientId: String,
        browserName: String,
        tabId: Int,
        windowId: Int? = nil,
        title: String,
        url: String? = nil,
        favIconUrl: String? = nil,
        audible: Bool,
        gain: Float = GainLimits.unity,
        isMuted: Bool = false,
        captureState: TabCaptureState = .idle,
        errorMessage: String? = nil,
        isPlaying: Bool? = nil,
        hasMedia: Bool? = nil,
        currentTime: Double? = nil,
        duration: Double? = nil,
        mediaTitle: String? = nil,
        mediaArtist: String? = nil,
        artworkUrl: String? = nil
    ) {
        self.id = "\(clientId):\(tabId)"
        self.clientId = clientId
        self.browserName = browserName
        self.tabId = tabId
        self.windowId = windowId
        self.title = title
        self.url = url
        self.favIconUrl = favIconUrl
        self.audible = audible
        self.gain = GainLimits.clamp(gain)
        self.isMuted = isMuted
        self.captureState = captureState
        self.errorMessage = errorMessage
        self.isPlaying = isPlaying
        self.hasMedia = hasMedia
        self.currentTime = GainLimits.clampMediaSeconds(currentTime)
        self.duration = GainLimits.clampMediaSeconds(duration)
        self.mediaTitle = mediaTitle
        self.mediaArtist = mediaArtist
        self.artworkUrl = artworkUrl
    }

    /// Clean hostname without leading `www.` extracted from `url` for compact UI subtitles.
    public var displayDomain: String? {
        guard let raw = url,
              let components = URLComponents(string: raw),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// True when the tab hosts a controllable media player (excludes calls/short notification pings).
    public var supportsPlaybackControls: Bool {
        hasMedia == true
    }

    /// True when the tab hosts seekable media with finite duration >= 15 seconds.
    public var supportsSeekControls: Bool {
        hasMedia == true && (duration ?? 0) >= 15.0
    }
}

public enum AudioPermissionStatus: Sendable, Equatable {
    case unknown
    case granted
    case possiblyDenied(appName: String)
}

public enum BridgeConnectionState: Sendable, Equatable {
    case stopped
    case listening(port: UInt16, connectedClients: Int)
    case failed(String)
}

public enum SafariBridgeStatus: Sendable, Equatable {
    case inactive
    case connected(tabCount: Int)
    case needsJavaScriptPermission
    case needsAutomationPermission
}
