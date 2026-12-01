import Foundation
import Observation
import os

private let playlistLog = ViewModelLogger(category: "Playlist")

// MARK: - TaskCanceller

/// Thread-safe bag that cancels all tracked tasks on `deinit` so `@MainActor`
/// view models do not leak long-lived notification observers or in-flight fetches.
private final class TaskCanceller: Sendable {
    private struct State {
        var observers: [Task<Void, Never>] = []
        var activeFetch: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    func trackObserver(_ task: Task<Void, Never>) {
        state.withLock { $0.observers.append(task) }
    }

    func setActiveFetch(_ task: Task<Void, Never>?) {
        let previous = state.withLock { s -> Task<Void, Never>? in
            let old = s.activeFetch
            s.activeFetch = task
            return old
        }
        previous?.cancel()
    }

    func cancelAll() {
        let (observers, fetch) = state.withLock { s -> ([Task<Void, Never>], Task<Void, Never>?) in
            let obs = s.observers
            let f = s.activeFetch
            s.observers.removeAll()
            s.activeFetch = nil
            return (obs, f)
        }
        fetch?.cancel()
        observers.forEach { $0.cancel() }
    }

    deinit {
        cancelAll()
    }
}

// MARK: - QueuedPlaylistLoader
//
// Seam that decouples PlaylistViewModel from CurrentQueueStore's concrete type.
// The default adapter (`CurrentQueuePlaylistLoader`) delegates to the store;
// tests inject a mock that returns controlled video arrays.

public protocol QueuedPlaylistLoader: Sendable {
    /// Returns the current play-queue videos tagged with playlist metadata,
    /// or `nil` if the given playlist ID is not the play queue.
    func loadQueuedVideos(for playlistId: String) async -> [Video]?
}

public struct CurrentQueuePlaylistLoader: QueuedPlaylistLoader {
    public init() {}
    public func loadQueuedVideos(for playlistId: String) async -> [Video]? {
        guard playlistId == CurrentQueueStore.playlistID else { return nil }
        let videos = await CurrentQueueStore.shared.videos
        return videos.enumerated().map { index, v in
            var copy = v
            copy.playlistId = CurrentQueueStore.playlistID
            copy.playlistIndex = index
            return copy
        }
    }
}

// MARK: - PlaylistViewModel
//
// Fetches and paginates the videos inside a single playlist.
// Mirrors the Android `PlaylistPresenter`.

@MainActor
@Observable
public final class PlaylistViewModel {
    public private(set) var videos: [Video] = []
    public private(set) var isLoading = false
    /// Becomes `true` after the first load attempt completes for the active `playlistId`.
    public private(set) var hasLoaded = false
    /// Session + channel identity that owns the currently cached `videos`.
    public private(set) var loadedAccountIdentity: String?
    public var error: Error?

    private var playlistId: String = ""
    private var nextPageToken: String?
    private var fetchTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var hasAuthToken = false
    private let api: any InnerTubeAPIProtocol
    private let queueLoader: any QueuedPlaylistLoader
    private let notificationCenter: NotificationCenter
    private let observerCanceller = TaskCanceller()

    public init(
        api: any InnerTubeAPIProtocol = InnerTubeAPI(),
        queueLoader: any QueuedPlaylistLoader = CurrentQueuePlaylistLoader(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.api = api
        self.queueLoader = queueLoader
        self.notificationCenter = notificationCenter
        observeFeedHideNotifications()
    }

    /// Cancels in-flight fetches and background notification observers.
    public func cancel() {
        loadGeneration &+= 1
        fetchTask = nil
        isLoading = false
        observerCanceller.cancelAll()
    }

    /// Awaits completion of the currently scheduled load task, if any.
    public func waitForCurrentLoad() async {
        await fetchTask?.value
    }

    /// Resets loaded videos and error state (e.g. when signing out of a private playlist).
    public func clear() {
        loadGeneration &+= 1
        fetchTask = nil
        observerCanceller.setActiveFetch(nil)
        playlistId = ""
        videos = []
        nextPageToken = nil
        error = nil
        isLoading = false
        hasLoaded = false
        hasAuthToken = false
        loadedAccountIdentity = nil
    }

    /// Surfaces an external load error (such as a failed token refresh), clearing any
    /// cached videos belonging to a different session or playlist so stale private items
    /// cannot remain visible.
    public func failLoad(error: Error, accountIdentity: String, playlistId: String) {
        loadGeneration &+= 1
        fetchTask = nil
        observerCanceller.setActiveFetch(nil)
        if loadedAccountIdentity != accountIdentity || self.playlistId != playlistId {
            videos = []
            nextPageToken = nil
        }
        self.playlistId = playlistId
        self.loadedAccountIdentity = accountIdentity
        self.isLoading = false
        self.hasLoaded = true
        self.error = error
    }

    /// Synchronously drops any cached videos if `accountIdentity` differs from the
    /// session/channel that loaded them, preventing stale private items from appearing
    /// while a new account's auth token is resolving.
    public func invalidateIfAccountChanged(_ accountIdentity: String) {
        guard loadedAccountIdentity != accountIdentity else { return }
        loadGeneration &+= 1
        fetchTask = nil
        observerCanceller.setActiveFetch(nil)
        videos = []
        nextPageToken = nil
        error = nil
        isLoading = false
        hasLoaded = false
        loadedAccountIdentity = nil
    }

    /// Syncs the API auth token and loads the playlist when the session/channel identity
    /// or playlist changes (or when `refresh` is requested), while leaving an already-loaded
    /// playlist undisturbed on routine background token rotations for the same session.
    public func syncSessionAndLoad(
        token: String?,
        accountIdentity: String,
        playlistId: String,
        refresh: Bool = false
    ) async {
        // Queue is purely local — never overwrite the shared API's auth token for it.
        if playlistId == CurrentQueueStore.playlistID {
            loadedAccountIdentity = accountIdentity
            load(playlistId: playlistId, refresh: refresh)
            return
        }
        let identityChanged = loadedAccountIdentity != accountIdentity
        if identityChanged {
            // Drop any cached videos from the previous account/channel before suspending.
            invalidateIfAccountChanged(accountIdentity)
            loadedAccountIdentity = accountIdentity
        }
        hasAuthToken = token != nil
        await api.setAuthToken(token)
        guard loadedAccountIdentity == accountIdentity else { return }
        if identityChanged {
            load(playlistId: playlistId, refresh: true)
        } else if refresh || self.playlistId != playlistId || (videos.isEmpty && !isLoading) {
            load(playlistId: playlistId, refresh: refresh)
        }
    }

    public func load(playlistId: String, refresh: Bool = false) {
        // ── Queue short-circuit ────────────────────────────────────────────────
        // Delegates to `queueLoader` so this ViewModel is not coupled to
        // CurrentQueueStore's concrete type or magic playlist ID.
        loadGeneration &+= 1
        let generation = loadGeneration
        error = nil
        let task = Task { [weak self] in
            guard let self else { return }
            if let queuedVideos = await self.queueLoader.loadQueuedVideos(for: playlistId) {
                guard !Task.isCancelled, self.loadGeneration == generation else { return }
                self.playlistId = playlistId
                self.videos = queuedVideos
                self.nextPageToken = nil
                self.isLoading = false
                self.hasLoaded = true
                return
            }
            guard !Task.isCancelled, self.loadGeneration == generation else { return }
            // ── Existing API path ──────────────────────────────────────────────────
            // If the same playlist is already loaded and no refresh was requested,
            // do nothing — this preserves scroll position when navigating back.
            if !refresh && self.playlistId == playlistId && !self.videos.isEmpty {
                self.hasLoaded = true
                return
            }
            if refresh || self.playlistId != playlistId {
                self.playlistId = playlistId
                self.videos = []
                self.nextPageToken = nil
                self.hasLoaded = false
            }
            await self.fetch(generation: generation)
        }
        fetchTask = task
        observerCanceller.setActiveFetch(task)
    }

    public func loadMoreIfNeeded(lastVideo: Video) {
        guard let last = videos.last, last.id == lastVideo.id,
            nextPageToken != nil, !isLoading
        else { return }
        let generation = loadGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            await self.fetch(generation: generation)
        }
        fetchTask = task
        observerCanceller.setActiveFetch(task)
    }

    private func fetch(generation: UInt64) async {
        guard loadGeneration == generation else { return }
        isLoading = true
        defer {
            if loadGeneration == generation {
                isLoading = false
                if !Task.isCancelled {
                    hasLoaded = true
                }
            }
        }
        let targetPlaylistId = self.playlistId
        let token = self.nextPageToken
        playlistLog.notice("fetchPlaylistVideos id=\(targetPlaylistId) page=\(token ?? "first")")
        do {
            let group = try await retryWithBackoff(label: "PlaylistVM") {
                try await api.fetchPlaylistVideos(playlistId: targetPlaylistId, continuationToken: token)
            }
            guard !Task.isCancelled, loadGeneration == generation else { return }
            // Tag each video with the playlistId and its position so the player
            // can navigate next/prev in the correct order. The offset accounts for
            // previously-loaded pages so indices are monotonically increasing.
            let offset = videos.count
            let tagged = group.videos.enumerated().map { (idx, v) -> Video in
                var copy = v
                copy.playlistId = targetPlaylistId
                copy.playlistIndex = offset + idx
                return copy
            }
            videos.append(contentsOf: tagged)
            nextPageToken = group.nextPageToken
            playlistLog.notice("fetchPlaylistVideos → \(tagged.count) videos (total \(self.videos.count))")
        } catch {
            guard !Task.isCancelled, loadGeneration == generation else { return }
            playlistLog.error("fetchPlaylistVideos error: \(String(describing: error))")
            self.error = error
        }
    }

    // MARK: - Feed hide handling

    private func observeFeedHideNotifications() {
        let center = notificationCenter
        observerCanceller.trackObserver(
            Task { [weak self] in
                for await note in center.notifications(named: .hideVideoFromFeed) {
                    guard let self, let videoId = note.userInfo?["videoId"] as? String else { continue }
                    self.videos.removeAll { $0.id == videoId }
                }
            })
        observerCanceller.trackObserver(
            Task { [weak self] in
                // #157: a video removed from Watch Later leaves the open Watch Later playlist.
                for await note in center.notifications(named: .watchLaterDidChange) {
                    guard let self, self.playlistId == "WL", note.userInfo?["added"] as? Bool == false,
                        let videoId = note.userInfo?["videoId"] as? String
                    else { continue }
                    self.videos.removeAll { $0.id == videoId }
                }
            })
        observerCanceller.trackObserver(
            Task { [weak self] in
                for await note in center.notifications(named: .hideChannelFromFeed) {
                    guard let self, let channelId = note.userInfo?["channelId"] as? String else { continue }
                    self.videos.removeAll { $0.channelId == channelId }
                }
            })
        observerCanceller.trackObserver(
            Task { [weak self] in
                for await _ in center.notifications(named: .activeChannelDidChange) {
                    guard let self, self.hasAuthToken, !self.playlistId.isEmpty,
                        self.playlistId != CurrentQueueStore.playlistID
                    else { continue }
                    self.load(playlistId: self.playlistId, refresh: true)
                }
            })
    }
}
