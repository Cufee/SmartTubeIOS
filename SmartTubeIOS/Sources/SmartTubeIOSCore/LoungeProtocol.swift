import Foundation

// MARK: - Lounge Protocol Models & Wire Framing
//
// Implements the YouTube TV Lounge Screen (`LOUNGE_SCREEN`) protocol used by
// YouTube's "Link with TV code" feature. Any native YouTube remote control
// (YouTube iOS/Android app, YouTube web, or compatible Lounge remotes) can pair
// with the 12-digit code, cast videos/queues, control playback, and receive
// real-time playback state updates (`nowPlaying`, `onStateChange`).

// MARK: - Identity

/// Persisted identity for this device acting as a YouTube Lounge TV screen.
public struct LoungeScreenIdentity: Codable, Equatable, Sendable {
    public var screenId: String
    public var deviceId: String
    public var screenName: String
    public var loungeToken: String?
    public var tokenExpiresAt: Date?

    public init(
        screenId: String,
        deviceId: String,
        screenName: String,
        loungeToken: String? = nil,
        tokenExpiresAt: Date? = nil
    ) {
        self.screenId = screenId
        self.deviceId = deviceId
        self.screenName = screenName
        self.loungeToken = loungeToken
        self.tokenExpiresAt = tokenExpiresAt
    }

    /// Returns `true` when the stored lounge token is missing or within `leeway` of expiry.
    public func needsTokenRefresh(now: Date = Date(), leeway: TimeInterval = 3600) -> Bool {
        guard let token = loungeToken, !token.isEmpty else { return true }
        guard let expiresAt = tokenExpiresAt else { return false }
        return expiresAt.timeIntervalSince(now) <= leeway
    }
}

// MARK: - Playback State & Snapshot

/// YouTube Lounge player state codes (matches YouTube IFrame / MDX state enum).
public enum LoungePlaybackState: Int, Equatable, Sendable {
    case unstarted = -1
    case ended = 0
    case playing = 1
    case paused = 2
    case buffering = 3
    case cued = 5
}

/// Complete snapshot of current TV playback reported to paired Lounge remotes.
public struct LoungePlaybackSnapshot: Equatable, Sendable {
    public var videoId: String?
    public var currentTime: TimeInterval
    public var duration: TimeInterval
    public var state: LoungePlaybackState
    public var cpn: String?
    public var ctt: String?
    public var listId: String?
    public var currentIndex: Int?
    public var hasPrevious: Bool
    public var hasNext: Bool
    public var playbackSpeed: Double
    public var volume: Int
    public var muted: Bool

    public init(
        videoId: String? = nil,
        currentTime: TimeInterval = 0,
        duration: TimeInterval = 0,
        state: LoungePlaybackState = .unstarted,
        cpn: String? = nil,
        ctt: String? = nil,
        listId: String? = nil,
        currentIndex: Int? = nil,
        hasPrevious: Bool = false,
        hasNext: Bool = false,
        playbackSpeed: Double = 1.0,
        volume: Int = 100,
        muted: Bool = false
    ) {
        self.videoId = videoId
        self.currentTime = currentTime
        self.duration = duration
        self.state = state
        self.cpn = cpn
        self.ctt = ctt
        self.listId = listId
        self.currentIndex = currentIndex
        self.hasPrevious = hasPrevious
        self.hasNext = hasNext
        self.playbackSpeed = playbackSpeed
        self.volume = volume
        self.muted = muted
    }

    public static let idle = LoungePlaybackSnapshot()
}

// MARK: - Connected Remote Device

/// A remote client (phone, browser, or third-party Lounge remote) connected to this screen.
public struct LoungeRemoteDevice: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let pairingType: String?

    public init(id: String, name: String, pairingType: String? = nil) {
        self.id = id
        self.name = name
        self.pairingType = pairingType
    }
}

// MARK: - Commands & Wire Events

/// A single decoded event from a YouTube Lounge BindChannel chunk.
public struct LoungeWireEvent: Equatable, Sendable {
    public let id: Int64
    public let command: LoungeCommand

    public init(id: Int64, command: LoungeCommand) {
        self.id = id
        self.command = command
    }
}

/// Typed commands received over the Lounge BindChannel stream.
public enum LoungeCommand: Equatable, Sendable {
    /// Session ID assigned by BindChannel (`["c", sid, ...]`).
    case sessionId(String)
    /// Google session ID assigned by BindChannel (`["S", gsessionid]`).
    case gSessionId(String)
    /// Cast/open a video or playlist at an optional start time (seconds).
    case setPlaylist(
        videoId: String?,
        videoIds: [String],
        listId: String?,
        currentIndex: Int?,
        currentTime: TimeInterval?,
        ctt: String?
    )
    /// Update the active cast queue without restarting playback.
    case updatePlaylist(videoIds: [String], listId: String?)
    /// Append a video to the end of the queue.
    case addVideo(videoId: String)
    /// Insert a video immediately after the current video ("Play next").
    case insertVideo(videoId: String)
    /// Remove a video from the queue.
    case removeVideo(videoId: String)
    /// Clear the queue.
    case clearPlaylist
    /// Seek active playback to `seconds`.
    case seekTo(seconds: TimeInterval)
    case play
    case pause
    case stopVideo
    case next
    case previous
    case getNowPlaying
    case getVolume
    case setVolume(volume: Int?, delta: Int?)
    case setPlaybackSpeed(speed: Double)
    case getDiscoveryDeviceId
    case remoteConnected(LoungeRemoteDevice)
    case remoteDisconnected(LoungeRemoteDevice)
    case loungeStatus(remotes: [LoungeRemoteDevice], hasScreen: Bool)
    case noop
    case unknown(String)
}

// MARK: - Errors

public enum LoungeError: Error, Equatable, Sendable, LocalizedError {
    case authExpired
    case unknownSID
    case sessionGone
    case notConnected
    case invalidResponse(String)
    case invalidChunkFraming(String)
    case httpError(statusCode: Int, body: String)

    public var errorDescription: String? {
        switch self {
        case .authExpired:
            return "YouTube TV session token expired"
        case .unknownSID:
            return "YouTube TV session expired"
        case .sessionGone:
            return "YouTube TV session closed"
        case .notConnected:
            return "TV remote session is not connected"
        case .invalidResponse(let detail):
            return "Invalid YouTube TV response: \(detail)"
        case .invalidChunkFraming(let detail):
            return "Malformed YouTube TV stream: \(detail)"
        case .httpError(let code, _):
            return "YouTube TV request failed (HTTP \(code))"
        }
    }
}

// MARK: - BindChannel Incremental Chunk Parser

/// Incremental UTF-8 byte parser for YouTube's BindChannel length-prefixed framing:
/// ```
/// <byte-length>\n
/// <JSON array of [eventId, [commandName, ...args]]>\n
/// ```
public struct LoungeChunkParser: Sendable {
    public static let maxChunkBytes = 4 * 1024 * 1024

    private enum State: Sendable {
        case readingLength
        case readingBody(expectedBytes: Int)
    }

    private var state: State = .readingLength
    private var buffer = Data()

    public init() {}

    /// Feeds incoming bytes and returns any complete events decoded so far.
    public mutating func feed(_ data: Data) throws -> [LoungeWireEvent] {
        guard !data.isEmpty else { return [] }
        buffer.append(data)
        var emitted: [LoungeWireEvent] = []

        while true {
            switch state {
            case .readingLength:
                guard let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) else {
                    if buffer.count > 64 {
                        throw LoungeError.invalidChunkFraming("chunk length header too long")
                    }
                    return emitted
                }
                let lineData = buffer[..<newlineIndex]
                buffer.removeSubrange(...newlineIndex)
                let line = String(decoding: lineData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty {
                    continue
                }
                guard let length = Int(line), length >= 0 else {
                    throw LoungeError.invalidChunkFraming("invalid chunk length '\(line)'")
                }
                guard length <= Self.maxChunkBytes else {
                    throw LoungeError.invalidChunkFraming("chunk length \(length) exceeds limit")
                }
                if length == 0 {
                    continue
                }
                state = .readingBody(expectedBytes: length)

            case .readingBody(let expectedBytes):
                guard buffer.count >= expectedBytes else {
                    return emitted
                }
                let bodyData = Data(buffer.prefix(expectedBytes))
                buffer.removeFirst(expectedBytes)
                state = .readingLength
                let chunkEvents = try Self.parseEventChunkJSON(bodyData)
                emitted.append(contentsOf: chunkEvents)
            }
        }
    }

    /// Verifies that no incomplete chunk remains when the stream closes.
    public func finish() throws {
        switch state {
        case .readingLength:
            let trailing = String(decoding: buffer, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trailing.isEmpty {
                throw LoungeError.invalidChunkFraming("trailing unframed data")
            }
        case .readingBody:
            throw LoungeError.invalidChunkFraming("incomplete chunk at end of stream")
        }
    }

    /// Parses a complete BindChannel response body (e.g. initial bind POST).
    public static func parseAll(_ data: Data) throws -> [LoungeWireEvent] {
        var parser = LoungeChunkParser()
        let events = try parser.feed(data)
        try parser.finish()
        return events
    }

    // MARK: - JSON decoding

    static func parseEventChunkJSON(_ data: Data) throws -> [LoungeWireEvent] {
        let trimmed = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let trimmedData = trimmed.data(using: .utf8) else {
            return []
        }
        guard let rawArray = try JSONSerialization.jsonObject(with: trimmedData) as? [Any] else {
            throw LoungeError.invalidResponse("chunk root is not a JSON array")
        }

        var events: [LoungeWireEvent] = []
        events.reserveCapacity(rawArray.count)

        for entry in rawArray {
            guard let pair = entry as? [Any], pair.count >= 2,
                let eventId = parseInt64(pair[0]),
                let tuple = pair[1] as? [Any], !tuple.isEmpty,
                let type = tuple[0] as? String, !type.isEmpty
            else {
                continue
            }
            let args = Array(tuple.dropFirst())
            let command = parseCommand(type: type, args: args)
            events.append(LoungeWireEvent(id: eventId, command: command))
        }
        return events
    }

    static func parseCommand(type: String, args: [Any]) -> LoungeCommand {
        let dict = args.first as? [String: Any]
        if let sessionOrTransport = parseSessionOrTransportCommand(type: type, args: args, dict: dict) {
            return sessionOrTransport
        }
        return parseQueueOrRemoteCommand(type: type, dict: dict)
    }

    private static func parseSessionOrTransportCommand(
        type: String,
        args: [Any],
        dict: [String: Any]?
    ) -> LoungeCommand? {
        switch type {
        case "c":
            guard let sid = parseString(args.first), !sid.isEmpty else { return .unknown(type) }
            return .sessionId(sid)
        case "S":
            guard let gsid = parseString(args.first), !gsid.isEmpty else { return .unknown(type) }
            return .gSessionId(gsid)
        case "noop":
            return .noop
        case "seekTo":
            guard let newTime = parseNonNegativeDouble(dict?["newTime"]) else { return .unknown(type) }
            return .seekTo(seconds: newTime)
        case "play":
            return .play
        case "pause":
            return .pause
        case "stopVideo":
            return .stopVideo
        case "next":
            return .next
        case "previous":
            return .previous
        case "getNowPlaying":
            return .getNowPlaying
        case "getVolume":
            return .getVolume
        case "setVolume":
            return .setVolume(volume: parseInt(dict?["volume"]), delta: parseInt(dict?["delta"]))
        case "setPlaybackSpeed":
            guard let speed = parsePositiveDouble(dict?["playbackSpeed"]) else { return .unknown(type) }
            return .setPlaybackSpeed(speed: speed)
        case "getDiscoveryDeviceId":
            return .getDiscoveryDeviceId
        default:
            return nil
        }
    }

    private static func parseQueueOrRemoteCommand(type: String, dict: [String: Any]?) -> LoungeCommand {
        switch type {
        case "setPlaylist":
            return .setPlaylist(
                videoId: parseNonEmptyString(dict?["videoId"]),
                videoIds: parseVideoIdList(dict?["videoIds"]),
                listId: parseNonEmptyString(dict?["listId"]),
                currentIndex: parseInt(dict?["currentIndex"]),
                currentTime: parseNonNegativeDouble(dict?["currentTime"]),
                ctt: parseNonEmptyString(dict?["ctt"])
            )
        case "updatePlaylist":
            return .updatePlaylist(
                videoIds: parseVideoIdList(dict?["videoIds"]),
                listId: parseNonEmptyString(dict?["listId"])
            )
        case "addVideo":
            guard let videoId = parseNonEmptyString(dict?["videoId"]) else { return .unknown(type) }
            return .addVideo(videoId: videoId)
        case "insertVideo":
            guard let videoId = parseNonEmptyString(dict?["videoId"]) else { return .unknown(type) }
            return .insertVideo(videoId: videoId)
        case "removeVideo":
            guard let videoId = parseNonEmptyString(dict?["videoId"]) else { return .unknown(type) }
            return .removeVideo(videoId: videoId)
        case "clearPlaylist":
            return .clearPlaylist
        case "remoteConnected":
            return .remoteConnected(parseRemoteDevice(dict))
        case "remoteDisconnected":
            return .remoteDisconnected(parseRemoteDevice(dict))
        case "loungeStatus":
            let (remotes, hasScreen) = parseLoungeStatusDevices(dict?["devices"])
            return .loungeStatus(remotes: remotes, hasScreen: hasScreen)
        default:
            return .unknown(type)
        }
    }

    // MARK: - Field parsing helpers

    private static func parseRemoteDevice(_ dict: [String: Any]?) -> LoungeRemoteDevice {
        let id = parseNonEmptyString(dict?["id"]) ?? UUID().uuidString
        let name = parseNonEmptyString(dict?["name"]) ?? "Remote Device"
        let pairingType = parseNonEmptyString(dict?["pairingType"])
        return LoungeRemoteDevice(id: id, name: name, pairingType: pairingType)
    }

    private static func parseLoungeStatusDevices(_ raw: Any?) -> ([LoungeRemoteDevice], Bool) {
        let entries: [[String: Any]]
        if let str = raw as? String, let data = str.data(using: .utf8),
            let parsed = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        {
            entries = parsed
        } else if let direct = raw as? [[String: Any]] {
            entries = direct
        } else {
            return ([], false)
        }

        var remotes: [LoungeRemoteDevice] = []
        var hasScreen = false
        for entry in entries {
            let type = parseNonEmptyString(entry["type"])
            if type == "LOUNGE_SCREEN" {
                hasScreen = true
            } else if type == "REMOTE_CONTROL" {
                remotes.append(parseRemoteDevice(entry))
            }
        }
        return (remotes, hasScreen)
    }

    private static func parseVideoIdList(_ raw: Any?) -> [String] {
        guard let str = parseString(raw) else { return [] }
        return str.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func parseString(_ raw: Any?) -> String? {
        switch raw {
        case let text as String:
            return text
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            return number.stringValue
        default:
            return nil
        }
    }

    private static func parseNonEmptyString(_ raw: Any?) -> String? {
        guard let trimmed = parseString(raw)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    private static func parseInt64(_ raw: Any?) -> Int64? {
        switch raw {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            return number.int64Value
        case let text as String:
            return Int64(text.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    private static func parseInt(_ raw: Any?) -> Int? {
        guard let value = parseInt64(raw) else { return nil }
        return Int(exactly: value)
    }

    private static func parseNonNegativeDouble(_ raw: Any?) -> Double? {
        guard let text = parseString(raw)?.trimmingCharacters(in: .whitespacesAndNewlines),
            let parsed = Double(text), parsed.isFinite, parsed >= 0
        else { return nil }
        return parsed
    }

    private static func parsePositiveDouble(_ raw: Any?) -> Double? {
        guard let parsed = parseNonNegativeDouble(raw), parsed > 0 else { return nil }
        return parsed
    }
}
