import Foundation
import Observation
import SmartTubeIOSCore
import os

#if canImport(UIKit)
import UIKit
#endif

let tvRemoteLog = Logger(subsystem: appSubsystem, category: "TVRemote")

// MARK: - Playback Bridge Seam

/// Events emitted by the active player (`PlaybackViewModel`) to `TVRemoteCoordinator`
/// so paired YouTube Lounge remotes stay in sync with tvOS playback.
public enum TVRemotePlaybackEvent: Equatable, Sendable {
    case videoReady(
        videoId: String,
        cpn: String,
        position: TimeInterval,
        duration: TimeInterval,
        isPlaying: Bool
    )
    case stateChanged(
        videoId: String,
        cpn: String,
        isPlaying: Bool,
        isBuffering: Bool,
        position: TimeInterval,
        duration: TimeInterval
    )
    case didSeek(
        videoId: String,
        cpn: String,
        position: TimeInterval,
        duration: TimeInterval,
        isPlaying: Bool
    )
    case progressTick(
        videoId: String,
        cpn: String,
        position: TimeInterval,
        duration: TimeInterval,
        isPlaying: Bool
    )
    case playbackEnded(videoId: String, cpn: String, duration: TimeInterval)
    case stopped
    case speedChanged(Double)
    case navigationChanged(hasPrevious: Bool, hasNext: Bool)
}

/// Narrow control interface between `TVRemoteCoordinator` and `PlaybackViewModel`.
/// Allows unit testing the coordinator with a lightweight fake player.
@MainActor
public protocol TVRemotePlaybackControlling: AnyObject {
    var currentVideoId: String? { get }
    var currentPlaylistId: String? { get }
    var currentPlaylistIndex: Int? { get }
    var currentCPN: String { get }
    var isPlaying: Bool { get }
    var isLoading: Bool { get }
    var videoEnded: Bool { get }
    var currentTime: TimeInterval { get }
    var duration: TimeInterval { get }
    var hasNext: Bool { get }
    var hasPrevious: Bool { get }
    var currentPlaybackSpeed: Double { get }
    var remoteVolume: Int { get }
    var isRemoteMuted: Bool { get }
    var onTVRemotePlaybackEvent: ((TVRemotePlaybackEvent) -> Void)? { get set }

    func loadRemoteVideo(_ video: Video, startPosition: TimeInterval?)
    func playForTVRemote()
    func pauseForTVRemote()
    func seekForTVRemote(to seconds: TimeInterval)
    func stopForTVRemote()
    func playNextForTVRemote()
    func playPreviousForTVRemote()
    func setPlaybackSpeedForTVRemote(_ speed: Double)
    func setVolumeForTVRemote(_ volume: Int)
    func attachCurrentVideoToQueueIfNeeded(index: Int, hasNext: Bool)
    func detachCurrentVideoFromQueue()
}

/// Request delivered to `MainTVTabView` to open `PlayerView` when a Lounge remote
/// casts a video while no player is currently on screen.
public struct RemotePlaybackRequest: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let video: Video
    public let startPosition: TimeInterval?

    public init(id: UUID = UUID(), video: Video, startPosition: TimeInterval? = nil) {
        self.id = id
        self.video = video
        self.startPosition = startPosition
    }
}

// MARK: - TVRemoteCoordinator

/// Owns the YouTube Lounge TV screen receiver lifecycle, pairing code state,
/// connected remote list, remote command dispatch, and outbound playback reporting.
@MainActor
@Observable
public final class TVRemoteCoordinator {

    /// Shared coordinator used by `MainTVTabView` so SwiftUI body re-evaluations
    /// never construct duplicate `LoungeClient` / `URLSession` instances.
    public static let shared = TVRemoteCoordinator()

    public enum ConnectionState: Equatable, Sendable {
        case disabled
        case disconnected
        case connecting
        case connected
        case error(String)

        public var label: String {
            switch self {
            case .disabled: return "Disabled"
            case .disconnected: return "Disconnected"
            case .connecting: return "Connecting…"
            case .connected: return "Connected"
            case .error(let message): return message
            }
        }
    }

    // MARK: - Observable UI state

    public private(set) var connectionState: ConnectionState = .disabled
    public private(set) var pairingCode: String?
    public private(set) var isFetchingCode = false
    public private(set) var pairingError: String?
    public internal(set) var connectedRemotes: [LoungeRemoteDevice] = []
    public private(set) var screenName: String
    /// Non-nil while a remote cast is presenting `PlayerView` from the root view.
    public var presentedRemotePlayback: RemotePlaybackRequest?

    // MARK: - Dependencies & Configuration

    let client: LoungeClient
    let queueStore: CurrentQueueStore
    let progressBroadcastInterval: TimeInterval
    private let reconnectMinDelay: Duration
    private let reconnectMaxDelay: Duration
    private let sleepFn: @Sendable (Duration) async throws -> Void

    // MARK: - Runtime state

    private var isEnabled = false
    private var isInBackground = false
    var activeSession: LoungeBindSession?
    private var connectionTask: Task<Void, Never>?
    private var connectionGeneration = 0
    private var identityGeneration = 0
    private var inFlightPairingGeneration: Int?

    struct OutboxEntry: Sendable {
        let fields: [(String, String)]
        let session: LoungeBindSession
    }
    let outboxContinuation: AsyncStream<OutboxEntry>.Continuation

    weak var activePlayer: (any TVRemotePlaybackControlling)?
    var activePlayerDismiss: (() -> Void)?

    // Remote playlist tracking context echoed in `nowPlaying` events.
    var remoteListId: String?
    var remoteCTT: String?
    var remoteCurrentIndex: Int?
    var remoteContextVideoId: String?

    // Outbound state-broadcast deduplication & throttling.
    var lastPublishedVideoId: String?
    var lastProgressBroadcastAt: Date = .distantPast

    // MARK: - Init

    public init(
        client: LoungeClient = LoungeClient(),
        queueStore: CurrentQueueStore = .shared,
        screenName: String? = nil,
        progressBroadcastInterval: TimeInterval = 5.0,
        reconnectMinDelay: Duration = .seconds(2),
        reconnectMaxDelay: Duration = .seconds(60),
        sleepFn: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        }
    ) {
        self.client = client
        self.queueStore = queueStore
        self.screenName = screenName ?? Self.defaultScreenName()
        self.progressBroadcastInterval = progressBroadcastInterval
        self.reconnectMinDelay = reconnectMinDelay
        self.reconnectMaxDelay = reconnectMaxDelay
        self.sleepFn = sleepFn

        let (stream, continuation) = AsyncStream.makeStream(of: OutboxEntry.self)
        self.outboxContinuation = continuation
        Task { [weak self, client] in
            for await entry in stream {
                do {
                    try await client.postCommand(entry.fields, session: entry.session)
                } catch let err as LoungeError
                    where err == .authExpired || err == .unknownSID || err == .sessionGone
                {
                    await MainActor.run { [weak self] in
                        guard let self, self.activeSession === entry.session else { return }
                        self.activeSession = nil
                        tvRemoteLog.notice("Lounge post failed with session error — restarting bind loop")
                        self.startConnectionLoop(forceTokenRefresh: err == .authExpired)
                    }
                } catch {
                    tvRemoteLog.debug("Lounge post failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    deinit {
        outboxContinuation.finish()
    }

    private static func defaultScreenName() -> String {
        #if os(tvOS) || os(iOS)
        let deviceName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !deviceName.isEmpty {
            return "\(deviceName) (SmartTube)"
        }
        return "Apple TV (SmartTube)"
        #else
        return "SmartTube TV"
        #endif
    }

    // MARK: - Lifecycle Controls

    /// Enables or disables the Lounge TV screen receiver.
    public func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled || (enabled && connectionTask == nil && !isInBackground) else {
            return
        }
        isEnabled = enabled
        if enabled {
            if !isInBackground {
                startConnectionLoop()
            } else {
                connectionState = .disconnected
            }
        } else {
            stopConnectionLoop(newState: .disabled)
        }
    }

    /// Cleanly disconnects the Lounge screen when the app enters the background so
    /// paired remotes immediately see `loungeScreenDisconnected`.
    public func handleBackground() {
        guard !isInBackground else { return }
        isInBackground = true
        if isEnabled {
            stopConnectionLoop(newState: .disconnected)
        }
    }

    /// Reconnects the Lounge screen when the app returns to the foreground.
    public func handleForeground() {
        guard isInBackground else { return }
        isInBackground = false
        if isEnabled {
            startConnectionLoop()
        }
    }

    /// Fetches a fresh 12-digit "Link with TV code" pairing code from YouTube.
    public func refreshPairingCode() async {
        let gen = identityGeneration
        guard inFlightPairingGeneration != gen else { return }
        inFlightPairingGeneration = gen
        isFetchingCode = true
        pairingError = nil
        defer {
            if inFlightPairingGeneration == gen {
                inFlightPairingGeneration = nil
                isFetchingCode = false
            }
        }

        do {
            let code = try await client.fetchPairingCode(defaultScreenName: screenName)
            guard identityGeneration == gen else { return }
            pairingCode = code
            if isEnabled && !isInBackground && connectionTask == nil {
                startConnectionLoop()
            }
            tvRemoteLog.notice("Fetched YouTube TV pairing code")
        } catch {
            guard identityGeneration == gen else { return }
            if error is CancellationError { return }
            pairingError = error.localizedDescription
            tvRemoteLog.error("Failed to fetch TV pairing code: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Resets the Lounge screen identity (invalidating all previously paired remotes),
    /// reconnects with a fresh screen ID, and generates a new pairing code.
    public func unlinkAllDevices() async {
        identityGeneration &+= 1
        inFlightPairingGeneration = nil
        isFetchingCode = false
        stopConnectionLoop(newState: isEnabled ? .disconnected : .disabled)
        pairingCode = nil
        pairingError = nil
        connectedRemotes = []
        await client.resetIdentity()
        if isEnabled && !isInBackground {
            startConnectionLoop()
            await refreshPairingCode()
        }
    }

    // MARK: - Active Player Registration

    /// Registers the currently visible `PlayerView`'s view model as the target for
    /// remote commands and the source of outbound `nowPlaying` / `onStateChange` events.
    public func registerActivePlayer(
        _ player: any TVRemotePlaybackControlling,
        onDismiss: @escaping () -> Void
    ) {
        if let previous = activePlayer, previous !== player {
            previous.onTVRemotePlaybackEvent = nil
        }
        activePlayer = player
        activePlayerDismiss = onDismiss
        player.onTVRemotePlaybackEvent = { [weak self] event in
            self?.handlePlaybackEvent(event)
        }
    }

    /// Unregisters `player` if it is still the active player (ignores stale tear-downs
    /// when a replacement player has already registered).
    public func unregisterActivePlayer(_ player: any TVRemotePlaybackControlling) {
        guard activePlayer === player else { return }
        player.onTVRemotePlaybackEvent = nil
        activePlayer = nil
        activePlayerDismiss = nil
        let hadPublishedVideo = lastPublishedVideoId != nil
        clearRemotePlaylistContext()
        lastPublishedVideoId = nil
        if hadPublishedVideo {
            postNowPlayingSnapshot(.idle)
        }
    }

    // MARK: - Connection Loop

    private func isLoopCurrent(_ generation: Int) -> Bool {
        !Task.isCancelled && connectionGeneration == generation && isEnabled && !isInBackground
    }

    private func startConnectionLoop(forceTokenRefresh: Bool = false) {
        connectionGeneration &+= 1
        let generation = connectionGeneration
        connectionTask?.cancel()
        connectionState = .connecting
        connectionTask = Task { [weak self] in
            await self?.runConnectionLoop(
                generation: generation,
                initialForceTokenRefresh: forceTokenRefresh
            )
        }
    }

    private func stopConnectionLoop(newState: ConnectionState) {
        connectionGeneration &+= 1
        connectionTask?.cancel()
        connectionTask = nil
        let sessionToTerminate = activeSession
        activeSession = nil
        connectedRemotes = []
        connectionState = newState
        if let sessionToTerminate {
            Task { [client] in
                await client.terminateSession(sessionToTerminate)
            }
        }
    }

    private func runConnectionLoop(
        generation: Int,
        initialForceTokenRefresh: Bool = false
    ) async {
        var backoff = reconnectMinDelay
        var forceTokenRefresh = initialForceTokenRefresh

        while isLoopCurrent(generation) {
            connectionState = .connecting
            let attemptStarted = Date()
            var receivedAnyEvent = false

            do {
                let session = try await establishSession(
                    generation: generation,
                    forceTokenRefresh: forceTokenRefresh
                )
                guard let session else { return }
                forceTokenRefresh = false
                receivedAnyEvent = try await pumpEventStreams(
                    session: session,
                    generation: generation
                )
                guard isLoopCurrent(generation) else { return }
                if activeSession === session { activeSession = nil }
                backoff = reconnectMinDelay
            } catch is CancellationError {
                if connectionGeneration == generation { activeSession = nil }
                return
            } catch let urlErr as URLError where urlErr.code == .cancelled && !isLoopCurrent(generation) {
                return
            } catch {
                guard isLoopCurrent(generation) else { return }
                let (nextForceRefresh, nextBackoff) = handleConnectionFailure(
                    error,
                    receivedAnyEvent: receivedAnyEvent,
                    attemptStarted: attemptStarted,
                    currentBackoff: backoff
                )
                forceTokenRefresh = nextForceRefresh
                do {
                    try await sleepFn(nextBackoff)
                } catch {
                    return
                }
                backoff = min(nextBackoff * 2, reconnectMaxDelay)
            }
        }
    }

    private func establishSession(
        generation: Int,
        forceTokenRefresh: Bool
    ) async throws -> LoungeBindSession? {
        let identity = try await client.ensureIdentity(
            defaultScreenName: screenName,
            forceTokenRefresh: forceTokenRefresh
        )
        guard isLoopCurrent(generation) else { return nil }
        screenName = identity.screenName

        let (session, initialCommands) = try await client.bindSession(identity: identity)
        guard isLoopCurrent(generation) else {
            Task { [client] in await client.terminateSession(session) }
            return nil
        }
        activeSession = session
        connectionState = .connected
        tvRemoteLog.notice("YouTube TV Lounge screen connected")

        for command in initialCommands {
            guard isLoopCurrent(generation) else { return nil }
            await handleIncomingCommand(command, session: session)
        }
        return session
    }

    /// Reopens the BindChannel long-poll (`RID=rpc`) on the same `SID` after normal
    /// server-side EOFs so neither inbound commands nor outbound posts are dropped
    /// during long-poll rotation. Returns to rebind only after consecutive empty EOFs.
    private func pumpEventStreams(
        session: LoungeBindSession,
        generation: Int
    ) async throws -> Bool {
        var receivedAnyEvent = false
        var consecutiveEmptyEOFs = 0

        while isLoopCurrent(generation) {
            var receivedOnThisPoll = false
            let stream = try await client.openEventStream(session: session)
            guard isLoopCurrent(generation) else { return receivedAnyEvent }

            for try await command in stream {
                guard isLoopCurrent(generation) else { return receivedAnyEvent }
                receivedAnyEvent = true
                receivedOnThisPoll = true
                await handleIncomingCommand(command, session: session)
            }

            guard isLoopCurrent(generation) else { return receivedAnyEvent }
            if receivedOnThisPoll {
                consecutiveEmptyEOFs = 0
                continue
            }
            consecutiveEmptyEOFs += 1
            try await sleepFn(reconnectMinDelay)
            if consecutiveEmptyEOFs >= 2 {
                break
            }
        }
        return receivedAnyEvent
    }

    private func handleConnectionFailure(
        _ error: Error,
        receivedAnyEvent: Bool,
        attemptStarted: Date,
        currentBackoff: Duration
    ) -> (forceTokenRefresh: Bool, sleepDelay: Duration) {
        activeSession = nil
        var forceTokenRefresh = false
        if let loungeErr = error as? LoungeError {
            if loungeErr == .authExpired {
                forceTokenRefresh = true
                tvRemoteLog.notice("Lounge token expired — will refresh and rebind")
            } else {
                tvRemoteLog.warning("Lounge session error: \(loungeErr.localizedDescription, privacy: .public)")
            }
            connectionState = .error(loungeErr.localizedDescription)
        } else {
            tvRemoteLog.warning("Lounge transport error: \(error.localizedDescription, privacy: .public)")
            connectionState = .error(error.localizedDescription)
        }
        let sleepDelay =
            (receivedAnyEvent || Date().timeIntervalSince(attemptStarted) >= 30)
            ? reconnectMinDelay
            : currentBackoff
        return (forceTokenRefresh, sleepDelay)
    }
}
