import Foundation

public enum GainLimits {
    public static let min: Float = 0.0
    public static let unity: Float = 1.0
    public static let max: Float = 2.0

    public static func clamp(_ value: Float) -> Float {
        guard value.isFinite else { return unity }
        return Swift.min(max, Swift.max(min, value))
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
        errorMessage: String? = nil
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
