import Foundation
import Testing
@testable import MySoundCore

@Suite("ProtocolMessages & GainLimits")
struct ProtocolMessagesTests {
    @Test("Gain clamping bounds and non-finite fallback")
    func gainClamping() {
        #expect(GainLimits.clamp(-0.5) == 0.0)
        #expect(GainLimits.clamp(0.4) == 0.4)
        #expect(GainLimits.clamp(1.0) == 1.0)
        #expect(GainLimits.clamp(2.5) == 2.0)
        #expect(GainLimits.clamp(.nan) == 1.0)
        #expect(GainLimits.clamp(.infinity) == 1.0)
    }

    @Test("ClientMessage JSON round-trip for hello, tabsUpdate, tabState, pong")
    func clientMessageRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let messages: [ClientMessage] = [
            .hello(version: 1, clientId: "client-1", browserName: "Chrome"),
            .tabsUpdate(
                clientId: "client-1",
                tabs: [
                    WireTab(
                        tabId: 123,
                        windowId: 1,
                        title: "YouTube - Lo-Fi",
                        url: "https://youtube.com",
                        favIconUrl: "https://youtube.com/favicon.ico",
                        audible: true,
                        gain: 1.25,
                        muted: false,
                        captureState: .active,
                        errorMessage: nil
                    )
                ]
            ),
            .tabState(
                clientId: "client-1",
                tabId: 123,
                gain: 0.4,
                muted: true,
                captureState: .needsActivation,
                errorMessage: "Click extension icon"
            ),
            .pong(timestamp: 1_700_000_000)
        ]

        for message in messages {
            let data = try encoder.encode(message)
            let decoded = try decoder.decode(ClientMessage.self, from: data)
            #expect(decoded == message)
        }
    }

    @Test("ServerMessage uses action key for commands and type key for welcome")
    func serverMessageWireFormat() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let setVolume = ServerMessage.setVolume(tabId: 123, gain: 0.4)
        let data = try encoder.encode(setVolume)
        let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(raw?["action"] as? String == "setVolume")
        #expect(raw?["tabId"] as? Int == 123)
        #expect(abs(((raw?["gain"] as? Double) ?? 0.0) - 0.4) < 0.001)
        #expect(try decoder.decode(ServerMessage.self, from: data) == setVolume)

        let welcome = ServerMessage.welcome(version: 1, serverName: "My-Sound")
        let welcomeData = try encoder.encode(welcome)
        let welcomeRaw = try JSONSerialization.jsonObject(with: welcomeData) as? [String: Any]
        #expect(welcomeRaw?["type"] as? String == "welcome")
        #expect(welcomeRaw?["version"] as? Int == 1)
        #expect(try decoder.decode(ServerMessage.self, from: welcomeData) == welcome)

        let otherMessages: [ServerMessage] = [
            .setMute(tabId: 77, muted: true),
            .resetTab(tabId: 77),
            .togglePlayPause(tabId: 77),
            .seekBy(tabId: 77, deltaSeconds: -10.0),
            .focusTab(tabId: 77),
            .requestSync,
            .ping(timestamp: 1_700_000_123)
        ]
        for msg in otherMessages {
            let d = try encoder.encode(msg)
            #expect(try decoder.decode(ServerMessage.self, from: d) == msg)
        }

        let clampedSeek = try decoder.decode(
            ServerMessage.self,
            from: encoder.encode(ServerMessage.seekBy(tabId: 77, deltaSeconds: 9999))
        )
        #expect(clampedSeek == .seekBy(tabId: 77, deltaSeconds: 300.0))

        let tab = BrowserTab(
            clientId: "c1",
            browserName: "Chrome",
            tabId: 5,
            title: "Meet",
            url: "https://www.youtube.com/watch?v=1",
            audible: true,
            isPlaying: true,
            hasMedia: true,
            currentTime: 1e20,
            duration: -5.0
        )
        #expect(tab.displayDomain == "youtube.com")
        #expect(tab.currentTime == GainLimits.maxMediaSeconds)
        #expect(tab.duration == nil)
        #expect(tab.supportsPlaybackControls == true)
        #expect(tab.supportsSeekControls == false)

        let youtubeTab = BrowserTab(
            clientId: "c1",
            browserName: "Chrome",
            tabId: 6,
            title: "Video",
            url: "https://www.youtube.com/watch?v=2",
            audible: true,
            isPlaying: true,
            hasMedia: true,
            currentTime: 40,
            duration: 300
        )
        #expect(youtubeTab.supportsPlaybackControls == true)
        #expect(youtubeTab.supportsSeekControls == true)

        let meetTab = BrowserTab(
            clientId: "c1",
            browserName: "Chrome",
            tabId: 7,
            title: "Google Meet",
            url: "https://meet.google.com/abc-defg-hij",
            audible: true,
            hasMedia: false
        )
        #expect(meetTab.supportsPlaybackControls == false)
        #expect(meetTab.supportsSeekControls == false)

        let shortPing = BrowserTab(
            clientId: "c1",
            browserName: "Chrome",
            tabId: 8,
            title: "Pillon",
            url: "https://app.example.com",
            audible: true,
            hasMedia: true,
            duration: 2.0
        )
        #expect(shortPing.supportsPlaybackControls == true)
        #expect(shortPing.supportsSeekControls == false)
    }
}
