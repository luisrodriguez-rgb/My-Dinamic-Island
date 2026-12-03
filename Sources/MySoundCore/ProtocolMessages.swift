import Foundation

public struct WireTab: Codable, Equatable, Sendable {
    public let tabId: Int
    public let windowId: Int?
    public let title: String
    public let url: String?
    public let favIconUrl: String?
    public let audible: Bool
    public let gain: Float
    public let muted: Bool
    public let captureState: TabCaptureState
    public let errorMessage: String?

    public init(
        tabId: Int,
        windowId: Int? = nil,
        title: String,
        url: String? = nil,
        favIconUrl: String? = nil,
        audible: Bool,
        gain: Float = GainLimits.unity,
        muted: Bool = false,
        captureState: TabCaptureState = .idle,
        errorMessage: String? = nil
    ) {
        self.tabId = tabId
        self.windowId = windowId
        self.title = title
        self.url = url
        self.favIconUrl = favIconUrl
        self.audible = audible
        self.gain = GainLimits.clamp(gain)
        self.muted = muted
        self.captureState = captureState
        self.errorMessage = errorMessage
    }

    public func toBrowserTab(clientId: String, browserName: String) -> BrowserTab {
        BrowserTab(
            clientId: clientId,
            browserName: browserName,
            tabId: tabId,
            windowId: windowId,
            title: title,
            url: url,
            favIconUrl: favIconUrl,
            audible: audible,
            gain: gain,
            isMuted: muted,
            captureState: captureState,
            errorMessage: errorMessage
        )
    }
}

public enum ClientMessage: Equatable, Sendable {
    case hello(version: Int, clientId: String, browserName: String)
    case tabsUpdate(clientId: String, tabs: [WireTab])
    case tabState(
        clientId: String,
        tabId: Int,
        gain: Float,
        muted: Bool,
        captureState: TabCaptureState,
        errorMessage: String?
    )
    case pong(timestamp: Int64)
}

extension ClientMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case version
        case clientId
        case browserName
        case tabs
        case tabId
        case gain
        case muted
        case captureState
        case errorMessage
        case timestamp
    }

    private enum MessageType: String, Codable {
        case hello
        case tabsUpdate
        case tabState
        case pong
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(MessageType.self, forKey: .type)
        switch type {
        case .hello:
            let version = try container.decode(Int.self, forKey: .version)
            let clientId = try container.decode(String.self, forKey: .clientId)
            let browserName = try container.decode(String.self, forKey: .browserName)
            self = .hello(version: version, clientId: clientId, browserName: browserName)

        case .tabsUpdate:
            let clientId = try container.decode(String.self, forKey: .clientId)
            let tabs = try container.decode([WireTab].self, forKey: .tabs)
            self = .tabsUpdate(clientId: clientId, tabs: tabs)

        case .tabState:
            let clientId = try container.decode(String.self, forKey: .clientId)
            let tabId = try container.decode(Int.self, forKey: .tabId)
            let gain = try container.decode(Float.self, forKey: .gain)
            let muted = try container.decode(Bool.self, forKey: .muted)
            let captureState = try container.decode(TabCaptureState.self, forKey: .captureState)
            let errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
            self = .tabState(
                clientId: clientId,
                tabId: tabId,
                gain: GainLimits.clamp(gain),
                muted: muted,
                captureState: captureState,
                errorMessage: errorMessage
            )

        case .pong:
            let timestamp = try container.decode(Int64.self, forKey: .timestamp)
            self = .pong(timestamp: timestamp)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .hello(version, clientId, browserName):
            try container.encode(MessageType.hello, forKey: .type)
            try container.encode(version, forKey: .version)
            try container.encode(clientId, forKey: .clientId)
            try container.encode(browserName, forKey: .browserName)

        case let .tabsUpdate(clientId, tabs):
            try container.encode(MessageType.tabsUpdate, forKey: .type)
            try container.encode(clientId, forKey: .clientId)
            try container.encode(tabs, forKey: .tabs)

        case let .tabState(clientId, tabId, gain, muted, captureState, errorMessage):
            try container.encode(MessageType.tabState, forKey: .type)
            try container.encode(clientId, forKey: .clientId)
            try container.encode(tabId, forKey: .tabId)
            try container.encode(GainLimits.clamp(gain), forKey: .gain)
            try container.encode(muted, forKey: .muted)
            try container.encode(captureState, forKey: .captureState)
            try container.encodeIfPresent(errorMessage, forKey: .errorMessage)

        case let .pong(timestamp):
            try container.encode(MessageType.pong, forKey: .type)
            try container.encode(timestamp, forKey: .timestamp)
        }
    }
}

public enum ServerMessage: Equatable, Sendable {
    case welcome(version: Int, serverName: String)
    case setVolume(tabId: Int, gain: Float)
    case setMute(tabId: Int, muted: Bool)
    case resetTab(tabId: Int)
    case requestSync
    case ping(timestamp: Int64)
}

extension ServerMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case action
        case version
        case serverName
        case tabId
        case gain
        case muted
        case timestamp
    }

    private enum ActionKind: String, Codable {
        case welcome
        case setVolume
        case setMute
        case resetTab
        case requestSync
        case ping
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind: ActionKind
        if let action = try container.decodeIfPresent(ActionKind.self, forKey: .action) {
            kind = action
        } else {
            kind = try container.decode(ActionKind.self, forKey: .type)
        }

        switch kind {
        case .welcome:
            let version = try container.decode(Int.self, forKey: .version)
            let serverName = try container.decode(String.self, forKey: .serverName)
            self = .welcome(version: version, serverName: serverName)

        case .setVolume:
            let tabId = try container.decode(Int.self, forKey: .tabId)
            let gain = try container.decode(Float.self, forKey: .gain)
            self = .setVolume(tabId: tabId, gain: GainLimits.clamp(gain))

        case .setMute:
            let tabId = try container.decode(Int.self, forKey: .tabId)
            let muted = try container.decode(Bool.self, forKey: .muted)
            self = .setMute(tabId: tabId, muted: muted)

        case .resetTab:
            let tabId = try container.decode(Int.self, forKey: .tabId)
            self = .resetTab(tabId: tabId)

        case .requestSync:
            self = .requestSync

        case .ping:
            let timestamp = try container.decode(Int64.self, forKey: .timestamp)
            self = .ping(timestamp: timestamp)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .welcome(version, serverName):
            try container.encode(ActionKind.welcome, forKey: .type)
            try container.encode(version, forKey: .version)
            try container.encode(serverName, forKey: .serverName)

        case let .setVolume(tabId, gain):
            try container.encode(ActionKind.setVolume, forKey: .action)
            try container.encode(tabId, forKey: .tabId)
            try container.encode(GainLimits.clamp(gain), forKey: .gain)

        case let .setMute(tabId, muted):
            try container.encode(ActionKind.setMute, forKey: .action)
            try container.encode(tabId, forKey: .tabId)
            try container.encode(muted, forKey: .muted)

        case let .resetTab(tabId):
            try container.encode(ActionKind.resetTab, forKey: .action)
            try container.encode(tabId, forKey: .tabId)

        case .requestSync:
            try container.encode(ActionKind.requestSync, forKey: .action)

        case let .ping(timestamp):
            try container.encode(ActionKind.ping, forKey: .action)
            try container.encode(timestamp, forKey: .timestamp)
        }
    }
}
