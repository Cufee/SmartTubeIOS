import Foundation

// MARK: - LoungeWireBuilder
//
// Builds URL query items, form-encoded payloads, and outbound event fields
// for the `LOUNGE_SCREEN` (TV receiver) side of YouTube's native Lounge API.

public enum LoungeWireBuilder {
    public static let defaultBaseURL: URL = {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.youtube.com"
        components.path = "/api/lounge"
        guard let url = components.url else {
            preconditionFailure("Invalid static YouTube Lounge base URL")
        }
        return url
    }()
    public static let appName = "lb-v4"
    public static let accessType = "permanent"
    public static let capabilities = "dsp,mic,dpa"
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Formats a 12-digit pairing code (e.g. `"035947702876"`) as `"035 947 702 876"`.
    public static func formatPairingCode(_ raw: String) -> String {
        let digits = raw.filter(\.isNumber)
        guard !digits.isEmpty else { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
        var groups: [Substring] = []
        var idx = digits.startIndex
        while idx < digits.endIndex {
            let end = digits.index(idx, offsetBy: 3, limitedBy: digits.endIndex) ?? digits.endIndex
            groups.append(digits[idx..<end])
            idx = end
        }
        return groups.joined(separator: " ")
    }

    /// Parses the pairing code returned by `/pairing/get_pairing_code?ctx=pair`.
    /// Accepts both plain-text digits (`"035947702876"`) and JSON (`{"code":"035947702876"}`).
    public static func parsePairingCodeResponse(_ data: Data) throws -> String {
        let text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, text.allSatisfy(\.isNumber) {
            return formatPairingCode(text)
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let code = json["code"] as? String
        {
            let digits = code.filter(\.isNumber)
            if !digits.isEmpty {
                return formatPairingCode(digits)
            }
        }
        throw LoungeError.invalidResponse("missing pairing code digits")
    }

    /// Encodes key-value pairs as `application/x-www-form-urlencoded` UTF-8 data.
    public static func formEncode(_ pairs: [(String, String)]) -> Data {
        let encoded =
            pairs
            .map { "\(formPercentEncode($0.0))=\(formPercentEncode($0.1))" }
            .joined(separator: "&")
        return Data(encoded.utf8)
    }

    private static let formAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    private static func formPercentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? value
    }

    /// Formats a non-negative playback timestamp in seconds using POSIX decimal formatting.
    public static func formatSeconds(_ seconds: TimeInterval) -> String {
        let safe = (seconds.isFinite && seconds > 0) ? seconds : 0
        return String(format: "%.3f", locale: posixLocale, safe)
    }

    /// Builds the `req0_*` form fields for a `nowPlaying` screen event.
    /// When `snapshot.videoId` is nil or empty, sends an empty `nowPlaying` (idle) payload
    /// so paired remotes cleanly clear active playback.
    public static func nowPlayingFields(snapshot: LoungePlaybackSnapshot) -> [(String, String)] {
        var fields: [(String, String)] = [
            ("req0__sc", "nowPlaying")
        ]
        guard let videoId = snapshot.videoId, !videoId.isEmpty else {
            fields.append(("req0_videoId", ""))
            return fields
        }

        let safePos = clampPosition(snapshot.currentTime, duration: snapshot.duration)
        fields.append(("req0_videoId", videoId))
        fields.append(("req0_state", String(snapshot.state.rawValue)))
        fields.append(("req0_currentTime", formatSeconds(safePos)))
        if snapshot.duration.isFinite && snapshot.duration > 0 {
            let dur = formatSeconds(snapshot.duration)
            fields.append(("req0_duration", dur))
            fields.append(("req0_seekableEndTime", dur))
        }
        fields.append(("req0_loadedTime", "0"))
        fields.append(("req0_seekableStartTime", "0"))
        fields.append(("req0_playabilityStatus", "OK"))
        if let cpn = snapshot.cpn, !cpn.isEmpty {
            fields.append(("req0_cpn", cpn))
        }
        if let ctt = snapshot.ctt, !ctt.isEmpty {
            fields.append(("req0_ctt", ctt))
        }
        if let listId = snapshot.listId, !listId.isEmpty {
            fields.append(("req0_listId", listId))
        }
        if let index = snapshot.currentIndex, index >= 0 {
            fields.append(("req0_currentIndex", String(index)))
        }
        return fields
    }

    /// Builds the `req0_*` form fields for an `onStateChange` screen event.
    public static func onStateChangeFields(snapshot: LoungePlaybackSnapshot) -> [(String, String)] {
        let safePos = clampPosition(snapshot.currentTime, duration: snapshot.duration)
        let resolvedCPN: String
        if let cpn = snapshot.cpn, !cpn.isEmpty {
            resolvedCPN = cpn
        } else {
            resolvedCPN = "foo"
        }
        var fields: [(String, String)] = [
            ("req0__sc", "onStateChange"),
            ("req0_state", String(snapshot.state.rawValue)),
            ("req0_currentTime", formatSeconds(safePos)),
            ("req0_loadedTime", "0"),
            ("req0_seekableStartTime", "0"),
            ("req0_cpn", resolvedCPN),
        ]
        if snapshot.duration.isFinite && snapshot.duration > 0 {
            let dur = formatSeconds(snapshot.duration)
            fields.append(("req0_duration", dur))
            fields.append(("req0_seekableEndTime", dur))
        }
        return fields
    }

    /// Builds the `req0_*` form fields for an `onVolumeChanged` screen event.
    public static func onVolumeChangedFields(volume: Int, muted: Bool) -> [(String, String)] {
        let clamped = min(max(volume, 0), 100)
        return [
            ("req0__sc", "onVolumeChanged"),
            ("req0_volume", String(clamped)),
            ("req0_muted", muted ? "true" : "false"),
        ]
    }

    /// Builds the `req0_*` form fields for an `onHasPreviousNextChanged` screen event.
    public static func onHasPreviousNextChangedFields(hasPrevious: Bool, hasNext: Bool) -> [(String, String)] {
        [
            ("req0__sc", "onHasPreviousNextChanged"),
            ("req0_hasPrevious", hasPrevious ? "true" : "false"),
            ("req0_hasNext", hasNext ? "true" : "false"),
        ]
    }

    /// Builds the `req0_*` form fields for an `onPlaybackSpeedChanged` screen event.
    public static func onPlaybackSpeedChangedFields(speed: Double) -> [(String, String)] {
        let safe = (speed.isFinite && speed > 0) ? speed : 1.0
        let formatted = String(format: "%g", locale: posixLocale, safe)
        return [
            ("req0__sc", "onPlaybackSpeedChanged"),
            ("req0_playbackSpeed", formatted),
        ]
    }

    /// Builds the `req0_*` form fields for a `setDiscoveryDeviceId` response.
    public static func discoveryDeviceIdFields(deviceId: String) -> [(String, String)] {
        [
            ("req0__sc", "setDiscoveryDeviceId"),
            ("req0_discoveryDeviceId", deviceId),
            ("req0_loungeDeviceId", deviceId),
        ]
    }

    /// Builds the query parameters common to all `LOUNGE_SCREEN` BindChannel calls.
    public static func bindQueryItems(
        screenName: String,
        deviceId: String,
        loungeToken: String,
        aid: Int64,
        rid: String,
        sid: String? = nil,
        gSessionId: String? = nil,
        extra: [(String, String)] = [],
        zx: String = randomCacheBuster()
    ) -> [URLQueryItem] {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "device", value: "LOUNGE_SCREEN"),
            URLQueryItem(name: "theme", value: "cl"),
            URLQueryItem(name: "capabilities", value: capabilities),
            URLQueryItem(name: "mdxVersion", value: "2"),
            URLQueryItem(name: "VER", value: "8"),
            URLQueryItem(name: "v", value: "2"),
            URLQueryItem(name: "t", value: "1"),
            URLQueryItem(name: "app", value: appName),
            URLQueryItem(name: "AID", value: String(aid)),
            URLQueryItem(name: "RID", value: rid),
            URLQueryItem(name: "zx", value: zx),
            URLQueryItem(name: "name", value: screenName),
            URLQueryItem(name: "id", value: deviceId),
            URLQueryItem(name: "loungeIdToken", value: loungeToken),
        ]
        if let sid {
            items.append(URLQueryItem(name: "SID", value: sid))
        }
        if let gSessionId {
            items.append(URLQueryItem(name: "gsessionid", value: gSessionId))
        }
        for (name, value) in extra {
            items.append(URLQueryItem(name: name, value: value))
        }
        return items
    }

    /// Classifies a non-200 HTTP response from `/api/lounge/bc/bind`.
    public static func classifyBindError(statusCode: Int, body: String) -> LoungeError? {
        guard statusCode != 200 else { return nil }
        if statusCode == 401 {
            return .authExpired
        }
        if statusCode == 400 && body.contains("Unknown SID") {
            return .unknownSID
        }
        if statusCode == 410 {
            return .sessionGone
        }
        return .httpError(statusCode: statusCode, body: String(body.prefix(200)))
    }

    public static func randomCacheBuster() -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<12).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }

    private static func clampPosition(_ position: TimeInterval, duration: TimeInterval) -> TimeInterval {
        guard position.isFinite, position > 0 else { return 0 }
        if duration.isFinite && duration > 0 {
            return min(position, duration)
        }
        return position
    }
}
