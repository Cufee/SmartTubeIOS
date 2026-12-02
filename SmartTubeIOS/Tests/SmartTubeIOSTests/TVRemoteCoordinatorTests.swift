import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

// MARK: - Fake Active Player

@MainActor
final class FakeTVRemotePlayer: TVRemotePlaybackControlling {
    var currentVideoId: String?
    var currentPlaylistId: String?
    var currentPlaylistIndex: Int?
    var currentCPN = "cpn-test-123"
    var isPlaying = false
    var isLoading = false
    var videoEnded = false
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var hasNext = false
    var hasPrevious = false
    var currentPlaybackSpeed = 1.0
    var remoteVolume = 100
    var isRemoteMuted = false
    var onTVRemotePlaybackEvent: ((TVRemotePlaybackEvent) -> Void)?

    var loadedCalls: [(video: Video, startPosition: TimeInterval?)] = []
    var playCount = 0
    var pauseCount = 0
    var seekTargets: [TimeInterval] = []
    var stopCount = 0
    var nextCount = 0
    var previousCount = 0
    var speedChanges: [Double] = []
    var volumeChanges: [Int] = []
    var attachedQueueIndices: [(index: Int, hasNext: Bool)] = []
    var detachQueueCount = 0

    func loadRemoteVideo(_ video: Video, startPosition: TimeInterval?) {
        loadedCalls.append((video, startPosition))
        currentVideoId = video.id
        currentPlaylistId = video.playlistId
        currentPlaylistIndex = video.playlistIndex
        currentTime = startPosition ?? 0
        isPlaying = true
    }

    func playForTVRemote() {
        playCount += 1
        isPlaying = true
    }

    func pauseForTVRemote() {
        pauseCount += 1
        isPlaying = false
    }

    func seekForTVRemote(to seconds: TimeInterval) {
        seekTargets.append(seconds)
        currentTime = seconds
    }

    func stopForTVRemote() {
        stopCount += 1
        isPlaying = false
    }

    func playNextForTVRemote() { nextCount += 1 }
    func playPreviousForTVRemote() { previousCount += 1 }

    func setPlaybackSpeedForTVRemote(_ speed: Double) {
        speedChanges.append(speed)
        currentPlaybackSpeed = speed
    }

    func setVolumeForTVRemote(_ volume: Int) {
        volumeChanges.append(volume)
        remoteVolume = volume
        isRemoteMuted = (volume == 0)
    }

    func attachCurrentVideoToQueueIfNeeded(index: Int, hasNext: Bool) {
        attachedQueueIndices.append((index, hasNext))
        currentPlaylistId = CurrentQueueStore.playlistID
        currentPlaylistIndex = index
        self.hasNext = hasNext
    }

    func detachCurrentVideoFromQueue() {
        detachQueueCount += 1
        currentPlaylistId = nil
        currentPlaylistIndex = nil
        hasNext = false
    }
}

// MARK: - TVRemoteCoordinatorTests

@Suite("TVRemoteCoordinator")
@MainActor
struct TVRemoteCoordinatorTests {

    private func makeFixture() -> (
        coordinator: TVRemoteCoordinator,
        transport: FakeLoungeTransport,
        session: LoungeBindSession,
        queueStore: CurrentQueueStore
    ) {
        let transport = FakeLoungeTransport()
        transport.onData { req in
            (Data(), FakeLoungeTransport.httpResponse(url: req.url, statusCode: 200))
        }
        let identityStore = LoungeIdentityStore(suiteName: "tvremote-id-\(UUID().uuidString)")
        let queueStore = CurrentQueueStore(suiteName: "tvremote-q-\(UUID().uuidString)")
        let client = LoungeClient(transport: transport, identityStore: identityStore)
        let identity = LoungeScreenIdentity(
            screenId: "scr-test",
            deviceId: "dev-test-uuid",
            screenName: "Living (SmartTube)",
            loungeToken: "tok-test"
        )
        let session = LoungeBindSession(
            identity: identity,
            loungeToken: "tok-test",
            sid: "SID-1",
            gSessionId: "GSID-1",
            initialEventId: 1
        )
        let coordinator = TVRemoteCoordinator(
            client: client,
            queueStore: queueStore,
            screenName: "Living (SmartTube)",
            progressBroadcastInterval: 5.0
        )
        return (coordinator, transport, session, queueStore)
    }

    private func waitForPostedCommand(
        transport: FakeLoungeTransport,
        command: String,
        afterIndex: Int = 0
    ) async -> FakeLoungeTransport.RecordedRequest {
        await transport.waitForRequest(afterIndex: afterIndex) {
            $0.formFields["req0__sc"] == command
        }
    }

    @Test("setPlaylist while idle presents remote player with exact videoId and startPosition")
    func setPlaylistPresentsWhenIdle() async {
        let (coordinator, _, session, _) = makeFixture()

        await coordinator.handleIncomingCommand(
            .setPlaylist(
                videoId: "dQw4w9WgXcQ",
                videoIds: [],
                listId: "RQ1",
                currentIndex: 0,
                currentTime: 123.5,
                ctt: "ctt-xyz"
            ),
            session: session
        )

        #expect(coordinator.presentedRemotePlayback?.video.id == "dQw4w9WgXcQ")
        #expect(coordinator.presentedRemotePlayback?.startPosition == 123.5)
    }

    @Test("setPlaylist while player is active loads in-place and populates multi-video queue")
    func setPlaylistLoadsInPlaceAndPopulatesQueue() async {
        let (coordinator, _, session, queueStore) = makeFixture()
        let player = FakeTVRemotePlayer()
        coordinator.registerActivePlayer(player, onDismiss: {})

        await coordinator.handleIncomingCommand(
            .setPlaylist(
                videoId: "vidB",
                videoIds: ["vidA", "vidB", "vidC"],
                listId: "PL99",
                currentIndex: 1,
                currentTime: 45.0,
                ctt: "ctt-2"
            ),
            session: session
        )

        #expect(coordinator.presentedRemotePlayback == nil)
        #expect(player.loadedCalls.count == 1)
        #expect(player.loadedCalls[0].video.id == "vidB")
        #expect(player.loadedCalls[0].video.playlistId == CurrentQueueStore.playlistID)
        #expect(player.loadedCalls[0].video.playlistIndex == 1)
        #expect(player.loadedCalls[0].startPosition == 45.0)
        let queuedIds = await queueStore.videos.map(\.id)
        #expect(queuedIds == ["vidA", "vidB", "vidC"])
    }

    @Test("Dispatches transport, seek, volume, speed, and stopVideo commands to active player")
    func dispatchesTransportCommands() async {
        let (coordinator, transport, session, _) = makeFixture()
        let player = FakeTVRemotePlayer()
        player.currentVideoId = "vid1"
        player.duration = 300
        var dismissed = false
        coordinator.registerActivePlayer(player) { dismissed = true }

        await coordinator.handleIncomingCommand(.play, session: session)
        await coordinator.handleIncomingCommand(.pause, session: session)
        await coordinator.handleIncomingCommand(.seekTo(seconds: 88.25), session: session)
        await coordinator.handleIncomingCommand(.next, session: session)
        await coordinator.handleIncomingCommand(.previous, session: session)
        await coordinator.handleIncomingCommand(.setPlaybackSpeed(speed: 1.75), session: session)
        await coordinator.handleIncomingCommand(.setVolume(volume: 60, delta: nil), session: session)
        await coordinator.handleIncomingCommand(.setVolume(volume: nil, delta: -15), session: session)
        await coordinator.handleIncomingCommand(.stopVideo, session: session)

        #expect(player.playCount == 1)
        #expect(player.pauseCount == 1)
        #expect(player.seekTargets == [88.25])
        #expect(player.nextCount == 1)
        #expect(player.previousCount == 1)
        #expect(player.speedChanges == [1.75])
        #expect(player.volumeChanges == [60, 45])
        #expect(player.stopCount == 1)
        #expect(dismissed == true)

        let idlePost = await waitForPostedCommand(transport: transport, command: "nowPlaying")
        #expect(idlePost.formFields["req0_videoId"]?.isEmpty == true)
    }

    @Test("Replies to getNowPlaying and getDiscoveryDeviceId with accurate Lounge payloads")
    func repliesToQueries() async {
        let (coordinator, transport, session, _) = makeFixture()
        let player = FakeTVRemotePlayer()
        player.currentVideoId = "abc12345678"
        player.currentCPN = "cpn-live-1"
        player.isPlaying = true
        player.currentTime = 77.5
        player.duration = 600.0
        coordinator.registerActivePlayer(player, onDismiss: {})

        await coordinator.handleIncomingCommand(.getNowPlaying, session: session)
        await coordinator.handleIncomingCommand(.getDiscoveryDeviceId, session: session)

        let np = await waitForPostedCommand(transport: transport, command: "nowPlaying")
        #expect(np.formFields["req0_videoId"] == "abc12345678")
        #expect(np.formFields["req0_state"] == "1")
        #expect(np.formFields["req0_currentTime"] == "77.500")
        #expect(np.formFields["req0_duration"] == "600.000")
        #expect(np.formFields["req0_cpn"] == "cpn-live-1")

        let disc = await waitForPostedCommand(transport: transport, command: "setDiscoveryDeviceId")
        #expect(disc.formFields["req0_discoveryDeviceId"] == "dev-test-uuid")
        #expect(disc.formFields["req0_loungeDeviceId"] == "dev-test-uuid")
    }

    @Test("Tracks connected remotes from loungeStatus, remoteConnected, and remoteDisconnected")
    func tracksConnectedRemotes() async {
        let (coordinator, _, session, _) = makeFixture()
        let feedlr = LoungeRemoteDevice(id: "rem-feedlr", name: "Feedlr TV Sync")
        let phone = LoungeRemoteDevice(id: "rem-phone", name: "John's iPhone", pairingType: "manual")

        await coordinator.handleIncomingCommand(.loungeStatus(remotes: [feedlr], hasScreen: true), session: session)
        #expect(coordinator.connectedRemotes == [feedlr])

        await coordinator.handleIncomingCommand(.remoteConnected(phone), session: session)
        #expect(coordinator.connectedRemotes == [feedlr, phone])

        await coordinator.handleIncomingCommand(.remoteDisconnected(feedlr), session: session)
        #expect(coordinator.connectedRemotes == [phone])
    }

    @Test("Queue commands resync active player index on removeVideo, clearPlaylist, and unattached append")
    func queueMutationCommandsResyncPlayer() async {
        let (coordinator, _, session, queueStore) = makeFixture()
        let player = FakeTVRemotePlayer()
        player.currentVideoId = "vid0"
        coordinator.registerActivePlayer(player, onDismiss: {})

        // Stale queue while player is unattached: addVideo resets to [vid0, vid2]
        await queueStore.replaceAll(with: [Video(id: "stale", title: "", channelTitle: "")])
        await coordinator.handleIncomingCommand(.addVideo(videoId: "vid2"), session: session)
        #expect(await queueStore.videos.map(\.id) == ["vid0", "vid2"])
        #expect(player.currentPlaylistIndex == 0)
        #expect(player.hasNext == true)

        await coordinator.handleIncomingCommand(.insertVideo(videoId: "vid1"), session: session)
        #expect(await queueStore.videos.map(\.id) == ["vid0", "vid1", "vid2"])

        // Advance active player to vid1 (index 1), then remove vid0 before it -> index shifts to 0
        player.currentVideoId = "vid1"
        player.currentPlaylistIndex = 1
        await coordinator.handleIncomingCommand(.removeVideo(videoId: "vid0"), session: session)
        #expect(await queueStore.videos.map(\.id) == ["vid1", "vid2"])
        #expect(player.currentPlaylistIndex == 0)

        await coordinator.handleIncomingCommand(.clearPlaylist, session: session)
        #expect(await queueStore.videos.isEmpty)
        #expect(player.detachQueueCount >= 1)
        #expect(player.currentPlaylistId == nil)
    }

    @Test("setPlaylist for already-playing video seeks only when delta > 2s and never reloads")
    func setPlaylistSameVideoSeeksWithoutReloading() async {
        let (coordinator, _, session, queueStore) = makeFixture()
        let player = FakeTVRemotePlayer()
        player.currentVideoId = "vidSame"
        player.currentTime = 50.0
        player.isPlaying = true
        coordinator.registerActivePlayer(player, onDismiss: {})

        await coordinator.handleIncomingCommand(
            .setPlaylist(
                videoId: "vidSame",
                videoIds: ["vidSame", "vidNext"],
                listId: "PL1",
                currentIndex: 0,
                currentTime: 51.0,
                ctt: "ctt-1"
            ),
            session: session
        )
        #expect(player.loadedCalls.isEmpty)
        #expect(player.seekTargets.isEmpty)
        #expect(await queueStore.videos.map(\.id) == ["vidSame", "vidNext"])

        await coordinator.handleIncomingCommand(
            .setPlaylist(
                videoId: "vidSame",
                videoIds: [],
                listId: "PL1",
                currentIndex: 0,
                currentTime: 120.0,
                ctt: "ctt-1"
            ),
            session: session
        )
        #expect(player.loadedCalls.isEmpty)
        #expect(player.seekTargets == [120.0])
        #expect(await queueStore.videos.map(\.id) == ["vidSame"])
    }

    @Test("Remote playlist metadata persists across queue advancement and clears on unrelated video")
    func remotePlaylistContextPersistsAcrossQueueAdvance() async {
        let (coordinator, _, session, _) = makeFixture()
        let player = FakeTVRemotePlayer()
        coordinator.registerActivePlayer(player, onDismiss: {})

        await coordinator.handleIncomingCommand(
            .setPlaylist(
                videoId: "vidA",
                videoIds: ["vidA", "vidB"],
                listId: "PL_REMOTE",
                currentIndex: 0,
                currentTime: 0,
                ctt: "ctt-keep"
            ),
            session: session
        )

        player.currentVideoId = "vidB"
        player.currentPlaylistId = CurrentQueueStore.playlistID
        player.currentPlaylistIndex = 1
        coordinator.handlePlaybackEvent(
            .videoReady(videoId: "vidB", cpn: "cpn2", position: 0, duration: 200, isPlaying: true)
        )
        let updated = coordinator.currentPlaybackSnapshot()
        #expect(updated.listId == "PL_REMOTE")
        #expect(updated.ctt == "ctt-keep")
        #expect(updated.currentIndex == 1)

        player.currentVideoId = "vidOther"
        player.currentPlaylistId = nil
        player.currentPlaylistIndex = nil
        coordinator.handlePlaybackEvent(
            .videoReady(videoId: "vidOther", cpn: "cpn3", position: 0, duration: 100, isPlaying: true)
        )
        let cleared = coordinator.currentPlaybackSnapshot()
        #expect(cleared.listId == nil)
        #expect(cleared.ctt == nil)
        #expect(cleared.currentIndex == nil)
    }

    @Test(
        "PlaybackViewModel retains seek target while not ready, clears videoEnded on seek, and backfills stub metadata")
    func playbackViewModelRemoteHelpers() {
        let vm = PlaybackViewModel()
        vm.isLoading = true
        vm.duration = 200
        vm.videoEnded = true
        vm.seek(to: 75)
        #expect(vm.savedPositionToRestore == 75)
        #expect(vm.currentTime == 75)
        #expect(vm.videoEnded == false)

        // Stub metadata backfill via playerInfo.didSet preserves queue fields
        vm.currentVideo = Video(
            id: "stub1",
            title: "",
            channelTitle: "",
            playlistId: CurrentQueueStore.playlistID,
            playlistIndex: 2
        )
        let resolved = Video(id: "stub1", title: "Real Title", channelTitle: "Real Channel")
        vm.playerInfo = PlayerInfo(
            video: resolved,
            formats: [],
            hlsURL: nil,
            dashURL: nil,
            captionTracks: [],
            trackingURLs: nil,
            endCards: []
        )
        #expect(vm.currentVideo?.title == "Real Title")
        #expect(vm.currentVideo?.channelTitle == "Real Channel")
        #expect(vm.currentVideo?.playlistId == CurrentQueueStore.playlistID)
        #expect(vm.currentVideo?.playlistIndex == 2)
    }

    @Test("AppSettings decodes tvRemoteEnabled with forward-compatible default")
    func appSettingsTvRemoteMigration() throws {
        let legacyJSON = Data("{}".utf8)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: legacyJSON)
        #if os(tvOS)
        #expect(decoded.tvRemoteEnabled == true)
        #else
        #expect(decoded.tvRemoteEnabled == false)
        #endif

        var modified = decoded
        modified.tvRemoteEnabled.toggle()
        let encoded = try JSONEncoder().encode(modified)
        let roundTripped = try JSONDecoder().decode(AppSettings.self, from: encoded)
        #expect(roundTripped.tvRemoteEnabled == modified.tvRemoteEnabled)
    }
}
