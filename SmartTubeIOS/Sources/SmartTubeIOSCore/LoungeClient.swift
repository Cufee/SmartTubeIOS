import Foundation
import os

private let loungeLog = Logger(subsystem: appSubsystem, category: "LoungeClient")

// MARK: - Transport Seam

/// Network transport abstraction for `LoungeClient`, allowing deterministic unit tests
/// with no live network traffic.
public protocol LoungeTransport: Sendable {
    /// Performs a bounded request and returns its body and HTTP response.
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Opens a long-lived HTTP response stream (used for `bc/bind` `RID=rpc` long-polling).
    func stream(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse)
}

/// Production `URLSession`-backed transport for YouTube Lounge endpoints.
public final class URLSessionLoungeTransport: LoungeTransport, Sendable {
    private let rpcSession: URLSession
    private let streamSession: URLSession

    public init(rpcTimeout: TimeInterval = 15, streamReadTimeout: TimeInterval = 90) {
        let rpcConfig = URLSessionConfiguration.ephemeral
        rpcConfig.timeoutIntervalForRequest = rpcTimeout
        rpcConfig.timeoutIntervalForResource = rpcTimeout * 2
        self.rpcSession = URLSession(configuration: rpcConfig)

        let streamConfig = URLSessionConfiguration.ephemeral
        // YouTube sends `noop` heartbeats roughly every 30s; a 90s read timeout
        // catches hung connections without dropping healthy idle streams.
        streamConfig.timeoutIntervalForRequest = streamReadTimeout
        streamConfig.timeoutIntervalForResource = 0
        self.streamSession = URLSession(configuration: streamConfig)
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await rpcSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LoungeError.invalidResponse("non-HTTP response")
        }
        return (data, http)
    }

    public func stream(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        let (asyncBytes, response) = try await streamSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LoungeError.invalidResponse("non-HTTP stream response")
        }

        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                var chunk = Data()
                chunk.reserveCapacity(4096)
                do {
                    for try await byte in asyncBytes {
                        chunk.append(byte)
                        // Flush on newline boundaries (BindChannel is newline-delimited)
                        // or when the buffer grows large so events arrive immediately.
                        if byte == UInt8(ascii: "\n") || chunk.count >= 4096 {
                            continuation.yield(chunk)
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty {
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return (stream, http)
    }
}

// MARK: - Bind Session

/// Holds the active YouTube Lounge BindChannel session identifiers and monotonic counters.
/// All mutations are serialized through the actor so concurrent event streaming and command
/// posting cannot corrupt `AID`, `RID`, or `ofs`.
public actor LoungeBindSession {
    public nonisolated let identity: LoungeScreenIdentity
    public nonisolated let loungeToken: String
    public nonisolated let sid: String
    public nonisolated let gSessionId: String

    private var lastEventId: Int64
    private var nextRID: Int64 = 2
    private var nextOfs: Int64 = 0

    public init(
        identity: LoungeScreenIdentity,
        loungeToken: String,
        sid: String,
        gSessionId: String,
        initialEventId: Int64
    ) {
        self.identity = identity
        self.loungeToken = loungeToken
        self.sid = sid
        self.gSessionId = gSessionId
        self.lastEventId = initialEventId
    }

    public func currentAID() -> Int64 {
        lastEventId
    }

    public func recordEventId(_ id: Int64) {
        if id > lastEventId {
            lastEventId = id
        }
    }

    func allocateCommandCounters() -> (aid: Int64, rid: Int64, ofs: Int64) {
        let aid = lastEventId
        let rid = nextRID
        let ofs = nextOfs
        nextRID += 1
        nextOfs += 1
        return (aid, rid, ofs)
    }
}

// MARK: - LoungeClient

/// Actor implementing the `LOUNGE_SCREEN` (TV receiver) side of YouTube's native Lounge API.
public actor LoungeClient {
    private let transport: any LoungeTransport
    private let identityStore: LoungeIdentityStore
    private let baseURL: URL

    /// Serializes outbound command POSTs so later commands cannot overtake earlier ones
    /// on the wire (preserving `RID` / `ofs` ordering).
    private var lastCommandTask: Task<Void, Never>?

    /// Coalesces concurrent `ensureIdentity` calls so simultaneous callers (e.g. bind loop
    /// and pairing-code fetch on fresh install) never mint two different screen IDs.
    private var inFlightIdentityTask: Task<LoungeScreenIdentity, Error>?
    private var identityGeneration = 0

    public init(
        transport: any LoungeTransport = URLSessionLoungeTransport(),
        identityStore: LoungeIdentityStore = .shared,
        baseURL: URL = LoungeWireBuilder.defaultBaseURL
    ) {
        self.transport = transport
        self.identityStore = identityStore
        self.baseURL = baseURL
    }

    // MARK: - Screen Identity & Token

    /// Returns a ready `LoungeScreenIdentity` with a valid `screenId`, `deviceId`, and `loungeToken`,
    /// creating or refreshing them as needed and persisting updates.
    public func ensureIdentity(
        defaultScreenName: String,
        forceTokenRefresh: Bool = false
    ) async throws -> LoungeScreenIdentity {
        if let existing = inFlightIdentityTask {
            if !forceTokenRefresh {
                return try await existing.value
            }
            // Let any in-flight screen creation settle first so we refresh its token
            // rather than minting a competing screen ID.
            _ = try? await existing.value
        }

        let gen = identityGeneration
        let task = Task<LoungeScreenIdentity, Error> {
            let stored = await self.identityStore.load()
            var current: LoungeScreenIdentity

            if let existing = stored, !existing.screenId.isEmpty {
                current = existing
            } else {
                let screenId = try await self.generateScreenId()
                guard self.identityGeneration == gen else { throw CancellationError() }
                let deviceId: String
                if let existingDeviceId = stored?.deviceId, !existingDeviceId.isEmpty {
                    deviceId = existingDeviceId
                } else {
                    deviceId = UUID().uuidString.lowercased()
                }
                let name: String
                if let existingName = stored?.screenName, !existingName.isEmpty {
                    name = existingName
                } else {
                    name = defaultScreenName
                }
                current = LoungeScreenIdentity(screenId: screenId, deviceId: deviceId, screenName: name)
                await self.identityStore.save(current)
            }

            if current.screenName.isEmpty {
                current.screenName = defaultScreenName
            }

            if forceTokenRefresh || current.needsTokenRefresh() {
                let refreshed = try await self.refreshLoungeToken(screenId: current.screenId)
                guard self.identityGeneration == gen else { throw CancellationError() }
                current.loungeToken = refreshed.token
                current.tokenExpiresAt = refreshed.expiresAt
                await self.identityStore.save(current)
            }

            return current
        }

        inFlightIdentityTask = task
        defer {
            if identityGeneration == gen {
                inFlightIdentityTask = nil
            }
        }
        return try await task.value
    }

    /// Clears the persisted screen identity so all previously paired remotes are unlinked
    /// and the next connect/code request creates a brand-new screen ID.
    public func resetIdentity() async {
        identityGeneration &+= 1
        inFlightIdentityTask?.cancel()
        inFlightIdentityTask = nil
        await identityStore.clear()
        loungeLog.notice("Lounge screen identity reset")
    }

    /// Updates the display name shown to paired remotes (e.g. "Living (SmartTube)").
    public func updateScreenName(_ name: String) async {
        guard var identity = await identityStore.load() else { return }
        identity.screenName = name
        await identityStore.save(identity)
    }

    /// Generates a new YouTube Lounge screen ID (`GET /pairing/generate_screen_id`).
    public func generateScreenId() async throws -> String {
        let url = baseURL.appendingPathComponent("pairing/generate_screen_id")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let (data, response) = try await transport.data(for: request)
        guard response.statusCode == 200 else {
            throw LoungeError.httpError(
                statusCode: response.statusCode,
                body: String(decoding: data.prefix(200), as: UTF8.self)
            )
        }
        let screenId = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !screenId.isEmpty else {
            throw LoungeError.invalidResponse("empty screenId")
        }
        loungeLog.notice("Generated new Lounge screenId")
        return screenId
    }

    /// Exchanges `screenId` for a fresh `loungeToken` (`POST /pairing/get_lounge_token_batch`).
    public func refreshLoungeToken(screenId: String) async throws -> (token: String, expiresAt: Date?) {
        let url = baseURL.appendingPathComponent("pairing/get_lounge_token_batch")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = LoungeWireBuilder.formEncode([("screen_ids", screenId)])

        let (data, response) = try await transport.data(for: request)
        guard response.statusCode == 200 else {
            throw LoungeError.httpError(
                statusCode: response.statusCode,
                body: String(decoding: data.prefix(200), as: UTF8.self)
            )
        }

        struct TokenBatchResponse: Decodable {
            struct ScreenEntry: Decodable {
                let screenId: String?
                let loungeToken: String?
                let expiration: Double?
            }
            let screens: [ScreenEntry]?
        }

        let decoded: TokenBatchResponse
        do {
            decoded = try JSONDecoder().decode(TokenBatchResponse.self, from: data)
        } catch {
            throw LoungeError.invalidResponse("unable to decode token batch")
        }
        guard let entry = decoded.screens?.first,
            let token = entry.loungeToken, !token.isEmpty
        else {
            throw LoungeError.invalidResponse("token batch missing loungeToken")
        }
        let expiresAt = entry.expiration.map { Date(timeIntervalSince1970: $0 / 1000.0) }
        loungeLog.notice("Refreshed Lounge token")
        return (token, expiresAt)
    }

    // MARK: - Pairing Code

    /// Requests a 12-digit "Link with TV code" pairing code formatted as `"XXX XXX XXX XXX"`.
    public func fetchPairingCode(defaultScreenName: String) async throws -> String {
        let identity = try await ensureIdentity(defaultScreenName: defaultScreenName)
        guard let loungeToken = identity.loungeToken, !loungeToken.isEmpty else {
            throw LoungeError.authExpired
        }

        guard
            var comps = URLComponents(
                url: baseURL.appendingPathComponent("pairing/get_pairing_code"),
                resolvingAgainstBaseURL: false
            )
        else {
            throw LoungeError.invalidResponse("bad pairing URL")
        }
        comps.queryItems = [URLQueryItem(name: "ctx", value: "pair")]
        guard let url = comps.url else {
            throw LoungeError.invalidResponse("bad pairing URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = LoungeWireBuilder.formEncode([
            ("lounge_token", loungeToken),
            ("screen_id", identity.screenId),
            ("screen_name", identity.screenName),
            ("access_type", LoungeWireBuilder.accessType),
            ("app", LoungeWireBuilder.appName),
            ("device_id", identity.deviceId),
            ("qr", "1"),
        ])

        let (data, response) = try await transport.data(for: request)
        if response.statusCode == 401 {
            // Token expired server-side: refresh once and retry.
            let refreshed = try await ensureIdentity(
                defaultScreenName: defaultScreenName,
                forceTokenRefresh: true
            )
            guard let freshToken = refreshed.loungeToken else { throw LoungeError.authExpired }
            request.httpBody = LoungeWireBuilder.formEncode([
                ("lounge_token", freshToken),
                ("screen_id", refreshed.screenId),
                ("screen_name", refreshed.screenName),
                ("access_type", LoungeWireBuilder.accessType),
                ("app", LoungeWireBuilder.appName),
                ("device_id", refreshed.deviceId),
                ("qr", "1"),
            ])
            let (retryData, retryResponse) = try await transport.data(for: request)
            guard retryResponse.statusCode == 200 else {
                throw LoungeError.httpError(
                    statusCode: retryResponse.statusCode,
                    body: String(decoding: retryData.prefix(200), as: UTF8.self)
                )
            }
            return try LoungeWireBuilder.parsePairingCodeResponse(retryData)
        }
        guard response.statusCode == 200 else {
            throw LoungeError.httpError(
                statusCode: response.statusCode,
                body: String(decoding: data.prefix(200), as: UTF8.self)
            )
        }
        return try LoungeWireBuilder.parsePairingCodeResponse(data)
    }

    // MARK: - BindChannel Lifecycle

    /// Opens a `LOUNGE_SCREEN` BindChannel session and returns both the session handle
    /// and any initial events returned in the handshake (such as `loungeStatus`, `getNowPlaying`,
    /// and `getDiscoveryDeviceId`).
    public func bindSession(
        identity: LoungeScreenIdentity
    ) async throws -> (session: LoungeBindSession, initialCommands: [LoungeCommand]) {
        guard let loungeToken = identity.loungeToken, !loungeToken.isEmpty else {
            throw LoungeError.authExpired
        }

        let url = try makeBindURL(
            identity: identity,
            loungeToken: loungeToken,
            aid: 0,
            rid: "1",
            extra: [("CVER", "1")]
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = LoungeWireBuilder.formEncode([("count", "0")])

        let (data, response) = try await transport.data(for: request)
        if let err = LoungeWireBuilder.classifyBindError(
            statusCode: response.statusCode,
            body: String(decoding: data.prefix(400), as: UTF8.self)
        ) {
            throw err
        }

        let events = try LoungeChunkParser.parseAll(data)
        var sid: String?
        var gSessionId: String?
        var maxEventId: Int64 = 0
        var initialCommands: [LoungeCommand] = []

        for event in events {
            if event.id > maxEventId { maxEventId = event.id }
            switch event.command {
            case .sessionId(let value):
                sid = value
            case .gSessionId(let value):
                gSessionId = value
            default:
                initialCommands.append(event.command)
            }
        }

        guard let resolvedSID = sid, let resolvedGSID = gSessionId else {
            throw LoungeError.invalidResponse("bind handshake missing SID or gsessionid")
        }

        let session = LoungeBindSession(
            identity: identity,
            loungeToken: loungeToken,
            sid: resolvedSID,
            gSessionId: resolvedGSID,
            initialEventId: maxEventId
        )
        loungeLog.notice("Lounge screen bound (initialEvents=\(initialCommands.count))")
        return (session, initialCommands)
    }

    /// Opens the long-poll GET `/bc/bind?...&RID=rpc&CI=0&TYPE=xmlhttp` stream and yields
    /// decoded commands as they arrive.
    public func openEventStream(
        session: LoungeBindSession
    ) async throws -> AsyncThrowingStream<LoungeCommand, Error> {
        let aid = await session.currentAID()
        let url = try makeBindURL(
            identity: session.identity,
            loungeToken: session.loungeToken,
            aid: aid,
            rid: "rpc",
            sid: session.sid,
            gSessionId: session.gSessionId,
            extra: [("CI", "0"), ("TYPE", "xmlhttp")]
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let (byteStream, response) = try await transport.stream(for: request)
        if response.statusCode != 200 {
            var preview = Data()
            do {
                for try await chunk in byteStream {
                    preview.append(chunk)
                    if preview.count >= 400 { break }
                }
            } catch {
                // Best-effort error body read.
            }
            if let err = LoungeWireBuilder.classifyBindError(
                statusCode: response.statusCode,
                body: String(decoding: preview, as: UTF8.self)
            ) {
                throw err
            }
            throw LoungeError.httpError(
                statusCode: response.statusCode,
                body: String(decoding: preview, as: UTF8.self)
            )
        }

        return AsyncThrowingStream<LoungeCommand, Error> { continuation in
            let task = Task {
                var parser = LoungeChunkParser()
                do {
                    for try await data in byteStream {
                        let events = try parser.feed(data)
                        for event in events {
                            await session.recordEventId(event.id)
                            switch event.command {
                            case .sessionId, .gSessionId:
                                continue
                            default:
                                continuation.yield(event.command)
                            }
                        }
                    }
                    try parser.finish()
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Posts a screen state event (e.g. `nowPlaying`, `onStateChange`, `onVolumeChanged`)
    /// on the active BindChannel session. Calls are serialized so wire order matches call order.
    public func postCommand(
        _ commandFields: [(String, String)],
        session: LoungeBindSession
    ) async throws {
        let previous = lastCommandTask
        let resultTask = Task<Void, Error> {
            await previous?.value
            try Task.checkCancellation()
            try await self.sendCommandSerialized(commandFields, session: session)
        }
        lastCommandTask = Task {
            _ = try? await resultTask.value
        }
        try await resultTask.value
    }

    private func sendCommandSerialized(
        _ commandFields: [(String, String)],
        session: LoungeBindSession
    ) async throws {
        let (aid, rid, ofs) = await session.allocateCommandCounters()
        let url = try makeBindURL(
            identity: session.identity,
            loungeToken: session.loungeToken,
            aid: aid,
            rid: String(rid),
            sid: session.sid,
            gSessionId: session.gSessionId
        )

        var bodyPairs: [(String, String)] = [
            ("count", "1"),
            ("ofs", String(ofs)),
        ]
        bodyPairs.append(contentsOf: commandFields)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = LoungeWireBuilder.formEncode(bodyPairs)

        let (data, response) = try await transport.data(for: request)
        if let err = LoungeWireBuilder.classifyBindError(
            statusCode: response.statusCode,
            body: String(decoding: data.prefix(400), as: UTF8.self)
        ) {
            throw err
        }
    }

    /// Sends a best-effort `TYPE=terminate` so connected remotes immediately receive
    /// `loungeScreenDisconnected` when SmartTube backgrounds or disables TV Remote.
    public func terminateSession(_ session: LoungeBindSession) async {
        let aid = await session.currentAID()
        guard
            let url = try? makeBindURL(
                identity: session.identity,
                loungeToken: session.loungeToken,
                aid: aid,
                rid: "99999",
                sid: session.sid,
                gSessionId: session.gSessionId,
                extra: [("TYPE", "terminate")]
            )
        else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = LoungeWireBuilder.formEncode([("count", "0")])
        _ = try? await transport.data(for: request)
    }

    // MARK: - URL Helper

    private func makeBindURL(
        identity: LoungeScreenIdentity,
        loungeToken: String,
        aid: Int64,
        rid: String,
        sid: String? = nil,
        gSessionId: String? = nil,
        extra: [(String, String)] = []
    ) throws -> URL {
        guard
            var comps = URLComponents(
                url: baseURL.appendingPathComponent("bc/bind"),
                resolvingAgainstBaseURL: false
            )
        else {
            throw LoungeError.invalidResponse("bad bind URL")
        }
        comps.queryItems = LoungeWireBuilder.bindQueryItems(
            screenName: identity.screenName,
            deviceId: identity.deviceId,
            loungeToken: loungeToken,
            aid: aid,
            rid: rid,
            sid: sid,
            gSessionId: gSessionId,
            extra: extra
        )
        guard let url = comps.url else {
            throw LoungeError.invalidResponse("failed to construct bind URL")
        }
        return url
    }
}
