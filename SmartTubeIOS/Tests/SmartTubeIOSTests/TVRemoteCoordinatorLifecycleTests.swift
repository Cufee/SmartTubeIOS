import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

// MARK: - TVRemoteCoordinatorLifecycleTests

@Suite("TVRemoteCoordinator Lifecycle")
@MainActor
struct TVRemoteCoordinatorLifecycleTests {

    private func makePreseededStore(
        prefix: String, screenId: String = "scr-1", token: String = "tok-1"
    ) async
        -> LoungeIdentityStore
    {
        let store = LoungeIdentityStore(suiteName: "\(prefix)-\(UUID().uuidString)")
        await store.save(
            LoungeScreenIdentity(
                screenId: screenId,
                deviceId: "dev-\(prefix)",
                screenName: "Living (SmartTube)",
                loungeToken: token,
                tokenExpiresAt: Date().addingTimeInterval(86_400)
            )
        )
        return store
    }

    private func configureBindHandler(on transport: FakeLoungeTransport, sid: String = "SID-1", gsid: String = "GSID-1")
    {
        transport.onData { req in
            let body = req.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if req.url?.path.hasSuffix("bc/bind") == true && body.contains("count=0")
                && !(req.url?.absoluteString.contains("TYPE=terminate") ?? false)
            {
                let chunk = FakeLoungeTransport.framedChunk(
                    #"[[0,["c","\#(sid)","",8]],[1,["S","\#(gsid)"]]]"#
                )
                return (chunk, FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
            }
            return (Data(), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
        }
    }

    @Test("Connection loop broadcasts playback events and terminates cleanly on background")
    func connectionLoopBroadcastsAndTerminates() async {
        let transport = FakeLoungeTransport()
        let identityStore = await makePreseededStore(prefix: "e2e")
        let queueStore = CurrentQueueStore(suiteName: "tvremote-e2e-q-\(UUID().uuidString)")
        configureBindHandler(on: transport, sid: "SID-E2E", gsid: "GSID-E2E")

        let streamLock = NSLock()
        nonisolated(unsafe) var streamContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        transport.onStream { req in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                streamLock.withLock { streamContinuation = continuation }
            }
            return (stream, FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
        }

        let coordinator = TVRemoteCoordinator(
            client: LoungeClient(transport: transport, identityStore: identityStore),
            queueStore: queueStore,
            screenName: "Living (SmartTube)",
            progressBroadcastInterval: 10.0,
            reconnectMinDelay: .zero,
            reconnectMaxDelay: .zero,
            sleepFn: { _ in }
        )

        let player = FakeTVRemotePlayer()
        coordinator.registerActivePlayer(player, onDismiss: {})
        coordinator.setEnabled(true)

        _ = await transport.waitForRequest { $0.queryItems["RID"] == "rpc" }
        #expect(coordinator.connectionState == .connected)

        let beforeNP = transport.requests.count
        coordinator.handlePlaybackEvent(
            .videoReady(videoId: "vidE2E", cpn: "cpn1", position: 12.0, duration: 180.0, isPlaying: true)
        )
        let np = await transport.waitForRequest(afterIndex: beforeNP) { $0.formFields["req0__sc"] == "nowPlaying" }
        #expect(np.formFields["req0_videoId"] == "vidE2E")
        #expect(np.formFields["req0_currentTime"] == "12.000")
        #expect(np.formFields["req0_state"] == "1")

        let beforeSeek = transport.requests.count
        coordinator.handlePlaybackEvent(
            .didSeek(videoId: "vidE2E", cpn: "cpn1", position: 95.5, duration: 180.0, isPlaying: true)
        )
        let seekPost = await transport.waitForRequest(afterIndex: beforeSeek) {
            $0.formFields["req0__sc"] == "onStateChange"
        }
        #expect(seekPost.formFields["req0_currentTime"] == "95.500")
        #expect(seekPost.formFields["req0_state"] == "1")

        let beforeEnd = transport.requests.count
        coordinator.handlePlaybackEvent(.playbackEnded(videoId: "vidE2E", cpn: "cpn1", duration: 180.0))
        let endPost = await transport.waitForRequest(afterIndex: beforeEnd) {
            $0.formFields["req0__sc"] == "onStateChange"
        }
        #expect(endPost.formFields["req0_state"] == "0")
        #expect(endPost.formFields["req0_currentTime"] == "180.000")

        let beforeTerminate = transport.requests.count
        coordinator.handleBackground()
        streamLock.withLock { streamContinuation?.finish() }
        let termReq = await transport.waitForRequest(afterIndex: beforeTerminate) {
            $0.queryItems["TYPE"] == "terminate"
        }
        #expect(coordinator.connectionState == .disconnected)
        #expect(termReq.queryItems["SID"] == "SID-E2E")
    }

    @Test("Clean long-poll EOF after events reopens stream on the same SID without rebinding")
    func cleanLongPollEOFReusesSameSID() async {
        let transport = FakeLoungeTransport()
        let identityStore = await makePreseededStore(prefix: "reuse-sid")
        let queueStore = CurrentQueueStore(suiteName: "tvremote-reuse-q-\(UUID().uuidString)")
        configureBindHandler(on: transport, sid: "SID-KEEP", gsid: "GSID-KEEP")

        let pollLock = NSLock()
        nonisolated(unsafe) var pollCount = 0
        nonisolated(unsafe) var secondPollCont: AsyncThrowingStream<Data, Error>.Continuation?
        transport.onStream { req in
            let currentPoll = pollLock.withLock {
                pollCount += 1
                return pollCount
            }
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                if currentPoll == 1 {
                    continuation.yield(FakeLoungeTransport.framedChunk(#"[[2,["noop"]]]"#))
                    continuation.finish()
                } else {
                    pollLock.withLock { secondPollCont = continuation }
                }
            }
            return (stream, FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
        }

        let coordinator = TVRemoteCoordinator(
            client: LoungeClient(transport: transport, identityStore: identityStore),
            queueStore: queueStore,
            screenName: "Living (SmartTube)",
            reconnectMinDelay: .seconds(5),
            reconnectMaxDelay: .seconds(30),
            sleepFn: { _ in }
        )

        coordinator.setEnabled(true)
        let firstPoll = await transport.waitForRequest { $0.queryItems["RID"] == "rpc" }
        let afterFirstPoll = transport.requests.count
        let secondPoll = await transport.waitForRequest(afterIndex: afterFirstPoll) {
            $0.queryItems["RID"] == "rpc"
        }

        #expect(firstPoll.queryItems["SID"] == "SID-KEEP")
        #expect(secondPoll.queryItems["SID"] == "SID-KEEP")
        #expect(secondPoll.queryItems["AID"] == "2")
        let bindCount = transport.requests.filter { $0.formFields["count"] == "0" }.count
        #expect(bindCount == 1)

        coordinator.setEnabled(false)
        pollLock.withLock { secondPollCont?.finish() }
    }

    @Test("Disabling mid-bind never sets .connected and terminates orphaned session")
    func disableMidBindDoesNotOverwriteState() async {
        let transport = FakeLoungeTransport()
        let identityStore = await makePreseededStore(prefix: "cancel")
        let queueStore = CurrentQueueStore(suiteName: "tvremote-cancel-q-\(UUID().uuidString)")

        let gateLock = NSLock()
        nonisolated(unsafe) var bindGate: CheckedContinuation<Void, Never>?
        transport.onData { req in
            let body = req.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if req.url?.path.hasSuffix("bc/bind") == true && body.contains("count=0")
                && !(req.url?.absoluteString.contains("TYPE=terminate") ?? false)
            {
                await withCheckedContinuation { cont in
                    gateLock.withLock { bindGate = cont }
                }
                let chunk = FakeLoungeTransport.framedChunk(
                    #"[[0,["c","SID-ORPHAN","",8]],[1,["S","GSID-ORPHAN"]]]"#
                )
                return (chunk, FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
            }
            return (Data(), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
        }

        let coordinator = TVRemoteCoordinator(
            client: LoungeClient(transport: transport, identityStore: identityStore),
            queueStore: queueStore,
            screenName: "Living (SmartTube)",
            reconnectMinDelay: .zero,
            reconnectMaxDelay: .zero,
            sleepFn: { _ in }
        )

        coordinator.setEnabled(true)
        _ = await transport.waitForRequest { $0.formFields["count"] == "0" }
        coordinator.setEnabled(false)
        #expect(coordinator.connectionState == .disabled)

        let pending = gateLock.withLock {
            let cont = bindGate
            bindGate = nil
            return cont
        }
        pending?.resume()

        let term = await transport.waitForRequest { $0.queryItems["TYPE"] == "terminate" }
        #expect(term.queryItems["SID"] == "SID-ORPHAN")
        #expect(coordinator.connectionState == .disabled)
    }

    @Test("Empty stream EOF sleeps reconnectMinDelay before retrying")
    func emptyStreamEOFSleepsBeforeRetry() async {
        let transport = FakeLoungeTransport()
        let identityStore = await makePreseededStore(prefix: "eof")
        let queueStore = CurrentQueueStore(suiteName: "tvremote-eof-q-\(UUID().uuidString)")
        configureBindHandler(on: transport, sid: "SID-EOF", gsid: "GSID-EOF")

        transport.onStream { req in
            let stream = AsyncThrowingStream<Data, Error> { $0.finish() }
            return (stream, FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
        }

        let (sleepStream, sleepCont) = AsyncStream.makeStream(of: Duration.self)
        let coordinator = TVRemoteCoordinator(
            client: LoungeClient(transport: transport, identityStore: identityStore),
            queueStore: queueStore,
            screenName: "Living (SmartTube)",
            reconnectMinDelay: .seconds(3),
            reconnectMaxDelay: .seconds(30),
            sleepFn: { duration in
                sleepCont.yield(duration)
                throw CancellationError()
            }
        )

        coordinator.setEnabled(true)
        var firstSleep: Duration?
        for await delay in sleepStream {
            firstSleep = delay
            break
        }
        coordinator.setEnabled(false)
        #expect(firstSleep == .seconds(3))
    }

    @Test("unlinkAllDevices invalidates in-flight refreshPairingCode so stale code cannot overwrite")
    func unlinkInvalidatesInFlightPairingCode() async {
        let transport = FakeLoungeTransport()
        let identityStore = await makePreseededStore(prefix: "unlink", screenId: "scr-old", token: "tok-old")
        let queueStore = CurrentQueueStore(suiteName: "tvremote-unlink-q-\(UUID().uuidString)")

        let gateLock = NSLock()
        nonisolated(unsafe) var firstCodeGate: CheckedContinuation<Void, Never>?
        nonisolated(unsafe) var codeCalls = 0
        let futureMs = (Date().timeIntervalSince1970 + 86_400) * 1000

        transport.onData { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("generate_screen_id") {
                return (Data("scr-new\n".utf8), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
            }
            if path.hasSuffix("get_lounge_token_batch") {
                let json =
                    #"{"screens":[{"screenId":"scr-new","loungeToken":"tok-new","expiration":\#(futureMs)}]}"#
                return (Data(json.utf8), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
            }
            if path.hasSuffix("get_pairing_code") {
                let callIdx = gateLock.withLock {
                    codeCalls += 1
                    return codeCalls
                }
                if callIdx == 1 {
                    await withCheckedContinuation { cont in
                        gateLock.withLock { firstCodeGate = cont }
                    }
                    return (Data("111111111111".utf8), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
                }
                return (Data("222222222222".utf8), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
            }
            return (Data(), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
        }

        let coordinator = TVRemoteCoordinator(
            client: LoungeClient(transport: transport, identityStore: identityStore),
            queueStore: queueStore,
            screenName: "Living (SmartTube)"
        )

        let staleFetch = Task { await coordinator.refreshPairingCode() }
        _ = await transport.waitForRequest { $0.url.path.hasSuffix("get_pairing_code") }

        await coordinator.unlinkAllDevices()

        let pending = gateLock.withLock {
            let cont = firstCodeGate
            firstCodeGate = nil
            return cont
        }
        pending?.resume()
        await staleFetch.value

        #expect(coordinator.pairingCode == nil)
    }
}
