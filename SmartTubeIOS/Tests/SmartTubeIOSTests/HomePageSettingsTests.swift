import Foundation
import Testing

@testable import SmartTubeIOSCore

// MARK: - HomePageSettingsTests

private struct SampleError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Queue loader that suspends on a continuation so tests can deterministically
/// verify that a canceled/superseded load cannot overwrite newer state.
private final class ControlledQueueLoader: QueuedPlaylistLoader, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[Video]?, Never>?
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var hasStarted = false

    func waitUntilStarted() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if hasStarted {
                lock.unlock()
                cont.resume()
            } else {
                startedContinuation = cont
                lock.unlock()
            }
        }
    }

    func finish(returning videos: [Video]?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: videos)
    }

    func loadQueuedVideos(for playlistId: String) async -> [Video]? {
        guard playlistId == "SUSPENDED_QUEUE" else { return nil }
        return await withCheckedContinuation { cont in
            lock.lock()
            continuation = cont
            hasStarted = true
            let started = startedContinuation
            startedContinuation = nil
            lock.unlock()
            started?.resume()
        }
    }
}

@Suite("HomePage setting & PlaylistViewModel auth lifecycle")
struct HomePageSettingsTests {

    private func decode(_ json: String) throws -> AppSettings {
        try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    }

    @Test("AppSettings.homePage defaults to .default")
    func defaultHomePage() {
        #expect(AppSettings().homePage == .default)
        #expect(HomePage.default.displayName == "Home")
        #expect(HomePage.library.displayName == "Library")
    }

    @Test("HomePage round-trips through AppSettings JSON encoding")
    func homePageRoundTrip() throws {
        let cases: [HomePage] = [
            .default,
            .library,
            .playlist(id: "WL", title: "Watch Later"),
            .playlist(id: "PLabc123", title: "Favorites"),
        ]
        for expected in cases {
            var settings = AppSettings()
            settings.homePage = expected
            let encoded = try JSONEncoder().encode(settings)
            let decoded = try JSONDecoder().decode(AppSettings.self, from: encoded)
            #expect(decoded.homePage == expected)
        }
    }

    @Test("Legacy AppSettings JSON without homePage decodes to .default and preserves other settings")
    func legacyJSONMissingHomePage() throws {
        let decoded = try decode(#"{"preferredQuality":"1080p","hideShorts":true}"#)
        #expect(decoded.homePage == .default)
        #expect(decoded.preferredQuality == .q1080)
        #expect(decoded.hideShorts == true)
    }

    @Test("Malformed homePage JSON falls back to .default without wiping other settings")
    func malformedHomePageFallsBackToDefault() throws {
        let malformedPayloads = [
            #"{"preferredQuality":"720p","homePage":"library"}"#,
            #"{"preferredQuality":"720p","homePage":{"kind":"unknown"}}"#,
            #"{"preferredQuality":"720p","homePage":{"kind":"playlist","playlistId":""}}"#,
            #"{"preferredQuality":"720p","homePage":{"kind":"playlist","playlistId":"   ","playlistTitle":"Empty"}}"#,
        ]
        for json in malformedPayloads {
            let decoded = try decode(json)
            #expect(decoded.homePage == .default)
            #expect(decoded.preferredQuality == .q720)
        }
    }

    @Test("HomePage.displayName falls back to playlist ID when title is blank")
    func displayNameFallback() {
        #expect(HomePage.playlist(id: "PLxyz", title: "  My Queue  ").displayName == "My Queue")
        #expect(HomePage.playlist(id: "PLxyz", title: "   ").displayName == "PLxyz")
        #expect(HomePage.playlist(id: "WL", title: "").displayName == "WL")
    }

    // MARK: - PlaylistViewModel session, auth & cancellation lifecycle

    @MainActor
    @Test("syncSessionAndLoad sets API token before fetching and skips refetch on same-session token rotation")
    func syncSessionOrdersTokenAndSkipsRotationRefetch() async throws {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(
            title: "Watch Later",
            videos: [Video(id: "vid1", title: "First", channelTitle: "Ch")]
        )
        let vm = PlaylistViewModel(api: mock, notificationCenter: NotificationCenter())

        await vm.syncSessionAndLoad(token: "token-1", accountIdentity: "signed-in:1:primary", playlistId: "WL")
        await vm.waitForCurrentLoad()

        #expect(vm.videos.map(\.id) == ["vid1"])
        let setIndex = try #require(mock.calls.firstIndex(where: { $0.method == "setAuthToken" }))
        let fetchIndex = try #require(mock.calls.firstIndex(where: { $0.method == "fetchPlaylistVideos" }))
        #expect(setIndex < fetchIndex)

        // Same session identity with a rotated access token must update API auth without refetching.
        let fetchesBeforeRotation = mock.calls.filter { $0.method == "fetchPlaylistVideos" }.count
        await vm.syncSessionAndLoad(token: "token-2", accountIdentity: "signed-in:1:primary", playlistId: "WL")
        await vm.waitForCurrentLoad()

        #expect(mock.calls.contains(where: { $0 == .init(method: "setAuthToken", args: ["token-2"]) }))
        #expect(mock.calls.filter { $0.method == "fetchPlaylistVideos" }.count == fetchesBeforeRotation)
    }

    @MainActor
    @Test("Account replacement while offscreen drops previous account's private videos before loading new account")
    func accountReplacementClearsPreviousAccountCache() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(
            title: "Watch Later",
            videos: [Video(id: "accountA-private", title: "Account A Secret", channelTitle: "Ch")]
        )
        let vm = PlaylistViewModel(api: mock, notificationCenter: NotificationCenter())

        await vm.syncSessionAndLoad(token: "token-A", accountIdentity: "signed-in:1:primary", playlistId: "WL")
        await vm.waitForCurrentLoad()
        #expect(vm.videos.map(\.id) == ["accountA-private"])

        // Account A signed out and Account B signed in while Home was offscreen.
        // Even if Account B's fetch fails, Account A's cached private videos must be gone.
        mock.errorToThrow = SampleError(message: "Network offline")
        await vm.syncSessionAndLoad(token: "token-B", accountIdentity: "signed-in:3:primary", playlistId: "WL")
        await vm.waitForCurrentLoad()

        #expect(vm.videos.isEmpty)
        #expect(vm.error != nil)
        #expect(vm.hasLoaded)

        // Retry succeeds for Account B and populates Account B's playlist.
        mock.errorToThrow = nil
        mock.playlistVideosResult = VideoGroup(
            title: "Watch Later",
            videos: [Video(id: "accountB-vid", title: "Account B Video", channelTitle: "Ch")]
        )
        await vm.syncSessionAndLoad(
            token: "token-B", accountIdentity: "signed-in:3:primary", playlistId: "WL", refresh: true
        )
        await vm.waitForCurrentLoad()
        #expect(vm.videos.map(\.id) == ["accountB-vid"])
    }

    @MainActor
    @Test("Sign-out from signed-in session triggers anonymous reload for public playlist")
    func signOutTriggersAnonymousReloadForPublicPlaylist() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(
            title: "Public",
            videos: [Video(id: "auth-vid", title: "Auth Item", channelTitle: "Ch")]
        )
        let vm = PlaylistViewModel(api: mock, notificationCenter: NotificationCenter())

        await vm.syncSessionAndLoad(token: "token-1", accountIdentity: "signed-in:1:primary", playlistId: "PLpublic")
        await vm.waitForCurrentLoad()
        #expect(vm.videos.map(\.id) == ["auth-vid"])

        // Permanent token failure signs user out (identity changes to signed-out, token is nil).
        mock.playlistVideosResult = VideoGroup(
            title: "Public",
            videos: [Video(id: "anon-vid", title: "Public Item", channelTitle: "Ch")]
        )
        await vm.syncSessionAndLoad(token: nil, accountIdentity: "signed-out:2", playlistId: "PLpublic")
        await vm.waitForCurrentLoad()
        #expect(vm.videos.map(\.id) == ["anon-vid"])
    }

    @MainActor
    @Test("failLoad surfaces refresh error and clears stale videos from another session")
    func failLoadClearsStaleSessionVideos() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(
            title: "Watch Later",
            videos: [Video(id: "stale-vid", title: "Stale", channelTitle: "Ch")]
        )
        let vm = PlaylistViewModel(api: mock, notificationCenter: NotificationCenter())

        await vm.syncSessionAndLoad(token: "token-A", accountIdentity: "signed-in:1:primary", playlistId: "WL")
        await vm.waitForCurrentLoad()
        #expect(vm.videos.map(\.id) == ["stale-vid"])

        vm.failLoad(
            error: SampleError(message: "Token refresh failed"),
            accountIdentity: "signed-in:2:primary",
            playlistId: "WL"
        )
        #expect(vm.videos.isEmpty)
        #expect(!vm.isLoading)
        #expect(vm.hasLoaded)
        #expect(vm.error != nil)
    }

    @MainActor
    @Test("Isolated activeChannelDidChange reloads playlist and stops after deinit")
    func activeChannelChangeReloadsAndStopsOnDeinit() async {
        let center = NotificationCenter()
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(
            title: "Watch Later",
            videos: [Video(id: "primary-vid", title: "Primary", channelTitle: "Ch")]
        )

        do {
            let vm = PlaylistViewModel(api: mock, notificationCenter: center)
            await vm.syncSessionAndLoad(token: "token-1", accountIdentity: "signed-in:1:primary", playlistId: "WL")
            await vm.waitForCurrentLoad()
            #expect(vm.videos.map(\.id) == ["primary-vid"])

            mock.playlistVideosResult = VideoGroup(
                title: "Watch Later",
                videos: [Video(id: "brand-vid", title: "Brand", channelTitle: "Ch")]
            )
            center.post(name: .activeChannelDidChange, object: nil)
            // Let the isolated notification stream task receive the posted notification.
            for _ in 0..<20 where vm.videos.map(\.id) != ["brand-vid"] {
                await Task.yield()
                await vm.waitForCurrentLoad()
            }
            #expect(vm.videos.map(\.id) == ["brand-vid"])
        }

        // After PlaylistViewModel is deallocated, posting on the center must not trigger any fetch.
        let callsAfterDeinit = mock.calls.count
        center.post(name: .activeChannelDidChange, object: nil)
        await Task.yield()
        #expect(mock.calls.count == callsAfterDeinit)
    }

    @MainActor
    @Test("Superseded queue load cannot overwrite newer playlist state")
    func supersededLoadCannotMutateNewerState() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(
            title: "New",
            videos: [Video(id: "new-vid", title: "New", channelTitle: "Ch")]
        )
        let queueLoader = ControlledQueueLoader()
        let vm = PlaylistViewModel(api: mock, queueLoader: queueLoader, notificationCenter: NotificationCenter())

        // Start a suspended queue load, then supersede it with a fresh playlist load.
        vm.load(playlistId: "SUSPENDED_QUEUE")
        await queueLoader.waitUntilStarted()

        vm.load(playlistId: "PLnew")
        await vm.waitForCurrentLoad()
        #expect(vm.videos.map(\.id) == ["new-vid"])

        // Resuming the canceled queue load must not overwrite `PLnew`'s videos.
        queueLoader.finish(returning: [Video(id: "stale-queue", title: "Stale", channelTitle: "Ch")])
        await Task.yield()
        #expect(vm.videos.map(\.id) == ["new-vid"])
    }

    @MainActor
    @Test("Loading Current Queue does not overwrite the shared API auth token")
    func currentQueueLoadPreservesSharedAPIToken() async {
        struct StubQueueLoader: QueuedPlaylistLoader {
            func loadQueuedVideos(for playlistId: String) async -> [Video]? {
                guard playlistId == CurrentQueueStore.playlistID else { return nil }
                return [Video(id: "queued-1", title: "Queued", channelTitle: "Ch")]
            }
        }
        let mock = MockInnerTubeAPI()
        let vm = PlaylistViewModel(
            api: mock, queueLoader: StubQueueLoader(), notificationCenter: NotificationCenter()
        )

        await mock.setAuthToken("valid-session-token")
        let tokenCallsBeforeQueue = mock.calls.filter { $0.method == "setAuthToken" }

        await vm.syncSessionAndLoad(
            token: nil,
            accountIdentity: "signed-in:1:primary",
            playlistId: CurrentQueueStore.playlistID
        )
        await vm.waitForCurrentLoad()

        #expect(vm.videos.map(\.id) == ["queued-1"])
        #expect(mock.calls.filter { $0.method == "setAuthToken" } == tokenCallsBeforeQueue)
    }

    @MainActor
    @Test("invalidateIfAccountChanged synchronously drops another account's cached videos before async auth")
    func invalidateIfAccountChangedDropsForeignCacheSynchronously() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(
            title: "Watch Later",
            videos: [Video(id: "accountA-secret", title: "Secret", channelTitle: "Ch")]
        )
        let vm = PlaylistViewModel(api: mock, notificationCenter: NotificationCenter())

        await vm.syncSessionAndLoad(token: "token-A", accountIdentity: "signed-in:1:primary", playlistId: "WL")
        await vm.waitForCurrentLoad()
        #expect(vm.videos.map(\.id) == ["accountA-secret"])
        #expect(vm.loadedAccountIdentity == "signed-in:1:primary")

        // Same account keeps cache intact.
        vm.invalidateIfAccountChanged("signed-in:1:primary")
        #expect(vm.videos.map(\.id) == ["accountA-secret"])

        // Different account clears synchronously with no await.
        vm.invalidateIfAccountChanged("signed-in:2:primary")
        #expect(vm.videos.isEmpty)
        #expect(vm.loadedAccountIdentity == nil)
        #expect(!vm.hasLoaded)
    }

    @MainActor
    @Test("clear resets videos, error, and hasLoaded")
    func clearResetsState() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(
            title: "Watch Later",
            videos: [Video(id: "vid1", title: "First", channelTitle: "Ch")]
        )
        let vm = PlaylistViewModel(api: mock, notificationCenter: NotificationCenter())

        await vm.syncSessionAndLoad(token: "token-1", accountIdentity: "signed-in:1:primary", playlistId: "WL")
        await vm.waitForCurrentLoad()
        #expect(!vm.videos.isEmpty)

        vm.clear()
        #expect(vm.videos.isEmpty)
        #expect(!vm.hasLoaded)
        #expect(!vm.isLoading)
        #expect(vm.error == nil)
    }
}
