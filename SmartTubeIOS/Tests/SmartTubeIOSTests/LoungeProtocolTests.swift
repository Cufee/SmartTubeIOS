import Foundation
import Testing

@testable import SmartTubeIOSCore

@Suite("LoungeProtocol")
struct LoungeProtocolTests {

    // MARK: - Chunk framing parser

    @Test("Parses multi-line BindChannel handshake chunk matching live YouTube output")
    func parsesMultiLineHandshake() throws {
        let body = """
            [[0,["c","C0A52D86D17291EA","",8]]
            ,[1,["S","_nPWYjd83APYwkAROqC2tot8i7tnZGG9YmCkxgrjAdc"]]
            ,[2,["loungeStatus",{"devices":"[{\\"type\\":\\"LOUNGE_SCREEN\\",\\"id\\":\\"screen-1\\",\\"name\\":\\"Living (SmartTube)\\"},{\\"type\\":\\"REMOTE_CONTROL\\",\\"id\\":\\"rem-1\\",\\"name\\":\\"Feedlr TV Sync\\"}]"}]]
            ,[3,["getNowPlaying"]]
            ,[4,["getDiscoveryDeviceId"]]
            ]
            """
        let bodyBytes = Data(body.utf8)
        var framed = Data("\(bodyBytes.count)\n".utf8)
        framed.append(bodyBytes)

        let events = try LoungeChunkParser.parseAll(framed)
        #expect(events.count == 5)
        #expect(events[0] == LoungeWireEvent(id: 0, command: .sessionId("C0A52D86D17291EA")))
        #expect(
            events[1] == LoungeWireEvent(id: 1, command: .gSessionId("_nPWYjd83APYwkAROqC2tot8i7tnZGG9YmCkxgrjAdc")))
        #expect(
            events[2]
                == LoungeWireEvent(
                    id: 2,
                    command: .loungeStatus(
                        remotes: [LoungeRemoteDevice(id: "rem-1", name: "Feedlr TV Sync")],
                        hasScreen: true
                    )
                )
        )
        #expect(events[3] == LoungeWireEvent(id: 3, command: .getNowPlaying))
        #expect(events[4] == LoungeWireEvent(id: 4, command: .getDiscoveryDeviceId))
    }

    @Test("Handles incremental byte-by-byte streaming across multiple chunks and multibyte UTF-8")
    func parsesStreamedMultibyteChunks() throws {
        let chunk1 = #"[[10,["remoteConnected",{"id":"r1","name":"John’s iPhone 📺","pairingType":"manual"}]]]"#
        let chunk2 = #"[[11,["seekTo",{"newTime":"123.456"}]]]"#
        let d1 = Data((chunk1 + "\n").utf8)
        let d2 = Data((chunk2 + "\n").utf8)

        var stream = Data()
        stream.append(Data("\n\(d1.count)\r\n".utf8))
        stream.append(d1)
        stream.append(Data("\(d2.count)\n".utf8))
        stream.append(d2)

        var parser = LoungeChunkParser()
        var decoded: [LoungeWireEvent] = []
        for byte in stream {
            decoded.append(contentsOf: try parser.feed(Data([byte])))
        }
        try parser.finish()

        #expect(decoded.count == 2)
        #expect(
            decoded[0]
                == LoungeWireEvent(
                    id: 10,
                    command: .remoteConnected(
                        LoungeRemoteDevice(id: "r1", name: "John’s iPhone 📺", pairingType: "manual")
                    )
                )
        )
        #expect(decoded[1] == LoungeWireEvent(id: 11, command: .seekTo(seconds: 123.456)))
    }

    @Test("Rejects incomplete, non-numeric, and oversized chunks")
    func rejectsMalformedChunks() {
        #expect(throws: LoungeError.self) {
            _ = try LoungeChunkParser.parseAll(Data("not-a-number\n[]\n".utf8))
        }
        #expect(throws: LoungeError.self) {
            _ = try LoungeChunkParser.parseAll(Data("100\n[[1,[\"noop\"]]]\n".utf8))
        }
        #expect(throws: LoungeError.self) {
            _ = try LoungeChunkParser.parseAll(Data("\(LoungeChunkParser.maxChunkBytes + 1)\n".utf8))
        }
    }

    // MARK: - Command parsing

    @Test("Parses setPlaylist with videoId, videoIds queue, currentTime, listId, currentIndex, and ctt")
    func parsesSetPlaylist() throws {
        let json = """
            [[7,["setPlaylist",{
                "videoId":"dQw4w9WgXcQ",
                "videoIds":"dQw4w9WgXcQ,abc12345678,xyz98765432",
                "listId":"RQ12345",
                "currentIndex":"1",
                "currentTime":"42.5",
                "ctt":"token-abc"
            }]]]
            """
        let data = Data(json.utf8)
        var framed = Data("\(data.count)\n".utf8)
        framed.append(data)

        let events = try LoungeChunkParser.parseAll(framed)
        #expect(
            events
                == [
                    LoungeWireEvent(
                        id: 7,
                        command: .setPlaylist(
                            videoId: "dQw4w9WgXcQ",
                            videoIds: ["dQw4w9WgXcQ", "abc12345678", "xyz98765432"],
                            listId: "RQ12345",
                            currentIndex: 1,
                            currentTime: 42.5,
                            ctt: "token-abc"
                        )
                    )
                ]
        )
    }

    @Test("Parses transport, queue, volume, and speed commands")
    func parsesTransportAndQueueCommands() throws {
        let json = """
            [
                [1,["play"]],
                [2,["pause"]],
                [3,["stopVideo"]],
                [4,["next"]],
                [5,["previous"]],
                [6,["setVolume",{"volume":"75","delta":"-5"}]],
                [7,["setPlaybackSpeed",{"playbackSpeed":"1.5"}]],
                [8,["addVideo",{"videoId":"vidAdd"}]],
                [9,["insertVideo",{"videoId":"vidIns"}]],
                [10,["removeVideo",{"videoId":"vidRem"}]],
                [11,["clearPlaylist"]],
                [12,["seekTo",{"newTime":"-10"}]],
                [13,["noop"]]
            ]
            """
        let data = Data(json.utf8)
        var framed = Data("\(data.count)\n".utf8)
        framed.append(data)

        let commands = try LoungeChunkParser.parseAll(framed).map(\.command)
        #expect(
            commands
                == [
                    .play,
                    .pause,
                    .stopVideo,
                    .next,
                    .previous,
                    .setVolume(volume: 75, delta: -5),
                    .setPlaybackSpeed(speed: 1.5),
                    .addVideo(videoId: "vidAdd"),
                    .insertVideo(videoId: "vidIns"),
                    .removeVideo(videoId: "vidRem"),
                    .clearPlaylist,
                    .unknown("seekTo"),  // negative seek rejected
                    .noop,
                ]
        )
    }

    // MARK: - Wire builders & formatting

    @Test("Formats and parses both plain-text and JSON pairing code responses")
    func pairingCodeParsingAndFormatting() throws {
        #expect(LoungeWireBuilder.formatPairingCode("035947702876") == "035 947 702 876")
        #expect(try LoungeWireBuilder.parsePairingCodeResponse(Data("035947702876\n".utf8)) == "035 947 702 876")
        #expect(
            try LoungeWireBuilder.parsePairingCodeResponse(Data(#"{"code":"123456789012"}"#.utf8))
                == "123 456 789 012"
        )
        #expect(throws: LoungeError.self) {
            _ = try LoungeWireBuilder.parsePairingCodeResponse(Data("<html>error</html>".utf8))
        }
    }

    @Test("Builds nowPlaying fields for active playback and idle teardown")
    func nowPlayingFields() {
        let active = LoungePlaybackSnapshot(
            videoId: "dQw4w9WgXcQ",
            currentTime: 250.5,
            duration: 213.0,
            state: .playing,
            cpn: "cpn-1",
            ctt: "ctt-1",
            listId: "list-1",
            currentIndex: 2
        )
        let activeMap = Dictionary(uniqueKeysWithValues: LoungeWireBuilder.nowPlayingFields(snapshot: active))
        #expect(activeMap["req0__sc"] == "nowPlaying")
        #expect(activeMap["req0_videoId"] == "dQw4w9WgXcQ")
        #expect(activeMap["req0_state"] == "1")
        // Position clamped to duration (250.5 -> 213.000)
        #expect(activeMap["req0_currentTime"] == "213.000")
        #expect(activeMap["req0_duration"] == "213.000")
        #expect(activeMap["req0_seekableEndTime"] == "213.000")
        #expect(activeMap["req0_cpn"] == "cpn-1")
        #expect(activeMap["req0_ctt"] == "ctt-1")
        #expect(activeMap["req0_listId"] == "list-1")
        #expect(activeMap["req0_currentIndex"] == "2")

        let idleMap = Dictionary(uniqueKeysWithValues: LoungeWireBuilder.nowPlayingFields(snapshot: .idle))
        #expect(idleMap["req0__sc"] == "nowPlaying")
        #expect(idleMap["req0_videoId"]?.isEmpty == true)
        #expect(idleMap["req0_state"] == nil)
    }

    @Test("Classifies BindChannel HTTP error codes accurately")
    func classifiesBindErrors() {
        #expect(LoungeWireBuilder.classifyBindError(statusCode: 200, body: "") == nil)
        #expect(LoungeWireBuilder.classifyBindError(statusCode: 401, body: "Expired") == .authExpired)
        #expect(LoungeWireBuilder.classifyBindError(statusCode: 400, body: "Unknown SID") == .unknownSID)
        #expect(LoungeWireBuilder.classifyBindError(statusCode: 410, body: "Gone") == .sessionGone)
        #expect(
            LoungeWireBuilder.classifyBindError(statusCode: 503, body: "Unavailable")
                == .httpError(statusCode: 503, body: "Unavailable")
        )
    }
}
