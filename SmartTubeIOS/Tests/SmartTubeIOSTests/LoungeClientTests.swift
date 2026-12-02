import Foundation
import Testing

@testable import SmartTubeIOSCore

// MARK: - Fake Transport

final class FakeLoungeTransport: LoungeTransport, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let url: URL
        let queryItems: [String: String]
        let formFields: [String: String]
    }

    private struct RequestWaiter {
        let afterIndex: Int
        let predicate: @Sendable (RecordedRequest) -> Bool
        let continuation: CheckedContinuation<RecordedRequest, Never>
    }

    private let lock = NSLock()
    private var recordedRequests: [RecordedRequest] = []
    private var requestWaiters: [RequestWaiter] = []
    private var dataHandler: (@Sendable (URLRequest) async throws -> (Data, HTTPURLResponse))?
    private var streamHandler:
        (@Sendable (URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse))?

    var requests: [RecordedRequest] {
        lock.withLock { recordedRequests }
    }

    /// Deterministically awaits the next recorded request at index >= `afterIndex` matching `predicate`.
    func waitForRequest(
        afterIndex: Int = 0,
        matching predicate: @escaping @Sendable (RecordedRequest) -> Bool
    ) async -> RecordedRequest {
        await withCheckedContinuation { continuation in
            let existing: RecordedRequest? = lock.withLock {
                if afterIndex < recordedRequests.count,
                    let match = recordedRequests[afterIndex...].first(where: predicate)
                {
                    return match
                }
                requestWaiters.append(
                    RequestWaiter(afterIndex: afterIndex, predicate: predicate, continuation: continuation)
                )
                return nil
            }
            if let existing {
                continuation.resume(returning: existing)
            }
        }
    }

    func onData(_ handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        lock.withLock { dataHandler = handler }
    }

    func onStream(
        _ handler: @escaping @Sendable (URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse)
    ) {
        lock.withLock { streamHandler = handler }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        record(request)
        let handler = lock.withLock { dataHandler }
        let url = request.url ?? LoungeWireBuilder.defaultBaseURL
        guard let handler else {
            return (Data(), Self.httpResponse(url: url, statusCode: 200))
        }
        return try await handler(request)
    }

    func stream(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        record(request)
        let handler = lock.withLock { streamHandler }
        let url = request.url ?? LoungeWireBuilder.defaultBaseURL
        guard let handler else {
            let empty = AsyncThrowingStream<Data, Error> { $0.finish() }
            return (empty, Self.httpResponse(url: url, statusCode: 200))
        }
        return try await handler(request)
    }

    private func record(_ request: URLRequest) {
        guard let url = request.url else { return }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }
        var form: [String: String] = [:]
        if let body = request.httpBody, let bodyStr = String(data: body, encoding: .utf8) {
            var fakeComps = URLComponents()
            fakeComps.percentEncodedQuery = bodyStr
            for item in fakeComps.queryItems ?? [] {
                form[item.name] = item.value ?? ""
            }
        }
        let rec = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            queryItems: query,
            formFields: form
        )
        let matched: [CheckedContinuation<RecordedRequest, Never>] = lock.withLock {
            let idx = recordedRequests.count
            recordedRequests.append(rec)
            var remaining: [RequestWaiter] = []
            var resumed: [CheckedContinuation<RecordedRequest, Never>] = []
            for waiter in requestWaiters {
                if idx >= waiter.afterIndex && waiter.predicate(rec) {
                    resumed.append(waiter.continuation)
                } else {
                    remaining.append(waiter)
                }
            }
            requestWaiters = remaining
            return resumed
        }
        for cont in matched {
            cont.resume(returning: rec)
        }
    }

    static func httpResponse(url: URL?, statusCode: Int) -> HTTPURLResponse {
        let resolvedURL = url ?? LoungeWireBuilder.defaultBaseURL
        guard
            let response = HTTPURLResponse(
                url: resolvedURL,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )
        else {
            preconditionFailure("Failed to construct HTTPURLResponse for test URL")
        }
        return response
    }

    static func framedChunk(_ json: String) -> Data {
        let body = Data((json + "\n").utf8)
        var out = Data("\(body.count)\n".utf8)
        out.append(body)
        return out
    }
}

// MARK: - LoungeClientTests

@Suite("LoungeClient")
struct LoungeClientTests {

    private func makeIsolatedStore() -> LoungeIdentityStore {
        LoungeIdentityStore(suiteName: "lounge-test-\(UUID().uuidString)")
    }

    @Test("ensureIdentity generates screenId once, fetches token, and reuses persisted identity")
    func ensureIdentityPersists() async throws {
        let transport = FakeLoungeTransport()
        let store = makeIsolatedStore()
        let futureMs = (Date().timeIntervalSince1970 + 86_400) * 1000

        transport.onData { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("generate_screen_id") {
                return (Data("scr_12345\n".utf8), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
            }
            if path.hasSuffix("get_lounge_token_batch") {
                let json = #"{"screens":[{"screenId":"scr_12345","loungeToken":"tok_abc","expiration":\#(futureMs)}]}"#
                return (Data(json.utf8), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
            }
            return (Data(), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 404))
        }

        let client = LoungeClient(transport: transport, identityStore: store)
        let first = try await client.ensureIdentity(defaultScreenName: "Living (SmartTube)")
        let second = try await client.ensureIdentity(defaultScreenName: "Living (SmartTube)")

        #expect(first.screenId == "scr_12345")
        #expect(first.loungeToken == "tok_abc")
        #expect(first.screenName == "Living (SmartTube)")
        #expect(second == first)
        #expect(transport.requests.count == 2)
    }

    @Test("fetchPairingCode refreshes token once on 401 and returns formatted 12-digit code")
    func fetchPairingCodeRetriesOn401() async throws {
        let transport = FakeLoungeTransport()
        let store = makeIsolatedStore()
        await store.save(
            LoungeScreenIdentity(
                screenId: "scr_1",
                deviceId: "dev-uuid-1",
                screenName: "Living (SmartTube)",
                loungeToken: "expired_tok",
                tokenExpiresAt: Date().addingTimeInterval(86_400)
            )
        )

        let attemptLock = NSLock()
        nonisolated(unsafe) var pairingAttempts = 0
        transport.onData { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("get_pairing_code") {
                let attempt = attemptLock.withLock {
                    pairingAttempts += 1
                    return pairingAttempts
                }
                if attempt == 1 {
                    return (Data("Expired".utf8), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 401))
                }
                return (Data("987654321098".utf8), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
            }
            if path.hasSuffix("get_lounge_token_batch") {
                let json = #"{"screens":[{"screenId":"scr_1","loungeToken":"fresh_tok"}]}"#
                return (Data(json.utf8), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
            }
            return (Data(), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 404))
        }

        let client = LoungeClient(transport: transport, identityStore: store)
        let code = try await client.fetchPairingCode(defaultScreenName: "Living (SmartTube)")

        #expect(code == "987 654 321 098")
        let pairingReqs = transport.requests.filter { $0.url.path.hasSuffix("get_pairing_code") }
        #expect(pairingReqs.count == 2)
        #expect(pairingReqs[0].formFields["lounge_token"] == "expired_tok")
        #expect(pairingReqs[1].formFields["lounge_token"] == "fresh_tok")
        #expect(pairingReqs[1].formFields["access_type"] == "permanent")
        #expect(pairingReqs[1].formFields["app"] == "lb-v4")
        #expect(pairingReqs[1].formFields["device_id"] == "dev-uuid-1")
    }

    @Test("bindSession parses SID/gsessionid and postCommand assigns monotonic RID and ofs")
    func bindAndPostCommands() async throws {
        let transport = FakeLoungeTransport()
        let store = makeIsolatedStore()
        let identity = LoungeScreenIdentity(
            screenId: "scr_1",
            deviceId: "dev-1",
            screenName: "Living (SmartTube)",
            loungeToken: "tok_1"
        )

        transport.onData { req in
            let body = req.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if body.contains("count=0") {
                let chunk = FakeLoungeTransport.framedChunk(
                    #"[[0,["c","SID_ABC","",8]],[1,["S","GSID_XYZ"]],[2,["getNowPlaying"]]]"#
                )
                return (chunk, FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
            }
            return (Data(), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
        }

        let client = LoungeClient(transport: transport, identityStore: store)
        let (session, initialCommands) = try await client.bindSession(identity: identity)

        #expect(session.sid == "SID_ABC")
        #expect(session.gSessionId == "GSID_XYZ")
        #expect(await session.currentAID() == 2)
        #expect(initialCommands == [.getNowPlaying])

        try await client.postCommand(
            LoungeWireBuilder.nowPlayingFields(
                snapshot: LoungePlaybackSnapshot(
                    videoId: "dQw4w9WgXcQ",
                    currentTime: 10,
                    duration: 120,
                    state: .playing
                )
            ),
            session: session
        )
        try await client.postCommand(
            LoungeWireBuilder.onStateChangeFields(
                snapshot: LoungePlaybackSnapshot(
                    videoId: "dQw4w9WgXcQ",
                    currentTime: 25,
                    duration: 120,
                    state: .paused
                )
            ),
            session: session
        )

        let postReqs = transport.requests.filter { $0.formFields["count"] == "1" }
        #expect(postReqs.count == 2)
        #expect(postReqs[0].queryItems["RID"] == "2")
        #expect(postReqs[0].queryItems["SID"] == "SID_ABC")
        #expect(postReqs[0].queryItems["gsessionid"] == "GSID_XYZ")
        #expect(postReqs[0].formFields["ofs"] == "0")
        #expect(postReqs[0].formFields["req0__sc"] == "nowPlaying")
        #expect(postReqs[1].queryItems["RID"] == "3")
        #expect(postReqs[1].formFields["ofs"] == "1")
        #expect(postReqs[1].formFields["req0__sc"] == "onStateChange")
    }

    @Test("openEventStream streams commands and updates session AID")
    func eventStreamAdvancesAID() async throws {
        let transport = FakeLoungeTransport()
        let store = makeIsolatedStore()
        let identity = LoungeScreenIdentity(
            screenId: "scr_1",
            deviceId: "dev-1",
            screenName: "Living (SmartTube)",
            loungeToken: "tok_1"
        )
        let session = LoungeBindSession(
            identity: identity,
            loungeToken: "tok_1",
            sid: "SID_1",
            gSessionId: "GSID_1",
            initialEventId: 4
        )

        transport.onStream { req in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(FakeLoungeTransport.framedChunk(#"[[5,["noop"]]]"#))
                continuation.yield(
                    FakeLoungeTransport.framedChunk(
                        #"[[6,["setPlaylist",{"videoId":"abc12345678","currentTime":"55.5"}]],[7,["seekTo",{"newTime":"90"}]]]"#
                    )
                )
                continuation.finish()
            }
            return (stream, FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
        }

        let client = LoungeClient(transport: transport, identityStore: store)
        let stream = try await client.openEventStream(session: session)
        var received: [LoungeCommand] = []
        for try await cmd in stream {
            received.append(cmd)
        }

        #expect(
            received
                == [
                    .noop,
                    .setPlaylist(
                        videoId: "abc12345678",
                        videoIds: [],
                        listId: nil,
                        currentIndex: nil,
                        currentTime: 55.5,
                        ctt: nil
                    ),
                    .seekTo(seconds: 90),
                ]
        )
        #expect(await session.currentAID() == 7)
    }

    @Test("concurrent ensureIdentity calls coalesce into a single screenId creation")
    func concurrentEnsureIdentityCoalesces() async throws {
        let transport = FakeLoungeTransport()
        let store = makeIsolatedStore()
        let futureMs = (Date().timeIntervalSince1970 + 86_400) * 1000

        let gateLock = NSLock()
        nonisolated(unsafe) var screenGate: CheckedContinuation<Void, Never>?
        nonisolated(unsafe) var screenIdCalls = 0

        transport.onData { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("generate_screen_id") {
                let callNumber = gateLock.withLock {
                    screenIdCalls += 1
                    return screenIdCalls
                }
                if callNumber == 1 {
                    await withCheckedContinuation { cont in
                        gateLock.withLock { screenGate = cont }
                    }
                }
                return (
                    Data("scr_single_\(callNumber)\n".utf8),
                    FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200)
                )
            }
            if path.hasSuffix("get_lounge_token_batch") {
                let json =
                    #"{"screens":[{"screenId":"scr_single_1","loungeToken":"tok_single","expiration":\#(futureMs)}]}"#
                return (Data(json.utf8), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
            }
            return (Data(), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 404))
        }

        let client = LoungeClient(transport: transport, identityStore: store)
        async let first = client.ensureIdentity(defaultScreenName: "Living (SmartTube)")
        _ = await transport.waitForRequest { $0.url.path.hasSuffix("generate_screen_id") }
        async let second = client.ensureIdentity(defaultScreenName: "Living (SmartTube)")
        await Task.yield()

        let cont = gateLock.withLock {
            let pending = screenGate
            screenGate = nil
            return pending
        }
        cont?.resume()

        let (id1, id2) = try await (first, second)
        #expect(id1 == id2)
        #expect(id1.screenId == "scr_single_1")
        #expect(gateLock.withLock { screenIdCalls } == 1)
    }
}
