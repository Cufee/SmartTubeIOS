import Foundation
import SmartTubeIOSCore

// MARK: - Outbound Playback Events & Snapshots

extension TVRemoteCoordinator {

    /// Handles playback events emitted by the active `PlaybackViewModel`.
    func handlePlaybackEvent(_ event: TVRemotePlaybackEvent) {
        switch event {
        case .videoReady(let videoId, let cpn, let position, let duration, let isPlaying):
            syncRemoteContext(for: videoId)
            lastPublishedVideoId = videoId
            lastProgressBroadcastAt = Date()
            let snapshot = makeSnapshot(
                videoId: videoId,
                cpn: cpn,
                position: position,
                duration: duration,
                state: isPlaying ? .playing : .paused
            )
            postNowPlayingSnapshot(snapshot)

        case .stateChanged(let videoId, let cpn, let isPlaying, let isBuffering, let position, let duration):
            let state: LoungePlaybackState = isBuffering ? .buffering : (isPlaying ? .playing : .paused)
            broadcastPlaybackUpdate(
                videoId: videoId,
                cpn: cpn,
                position: position,
                duration: duration,
                state: state
            )

        case .didSeek(let videoId, let cpn, let position, let duration, let isPlaying):
            broadcastPlaybackUpdate(
                videoId: videoId,
                cpn: cpn,
                position: position,
                duration: duration,
                state: isPlaying ? .playing : .paused
            )

        case .progressTick(let videoId, let cpn, let position, let duration, let isPlaying):
            handleProgressTick(
                videoId: videoId,
                cpn: cpn,
                position: position,
                duration: duration,
                isPlaying: isPlaying
            )

        case .playbackEnded(let videoId, let cpn, let duration):
            let snapshot = makeSnapshot(
                videoId: videoId,
                cpn: cpn,
                position: duration,
                duration: duration,
                state: .ended
            )
            lastProgressBroadcastAt = Date()
            postStateChangeSnapshot(snapshot)

        case .stopped:
            clearRemotePlaylistContext()
            lastPublishedVideoId = nil
            postNowPlayingSnapshot(.idle)

        case .speedChanged(let speed):
            postFields(LoungeWireBuilder.onPlaybackSpeedChangedFields(speed: speed))

        case .navigationChanged(let hasPrevious, let hasNext):
            postFields(
                LoungeWireBuilder.onHasPreviousNextChangedFields(
                    hasPrevious: hasPrevious,
                    hasNext: hasNext
                )
            )
        }
    }

    private func broadcastPlaybackUpdate(
        videoId: String,
        cpn: String,
        position: TimeInterval,
        duration: TimeInterval,
        state: LoungePlaybackState
    ) {
        syncRemoteContext(for: videoId)
        let snapshot = makeSnapshot(
            videoId: videoId,
            cpn: cpn,
            position: position,
            duration: duration,
            state: state
        )
        lastProgressBroadcastAt = Date()
        if lastPublishedVideoId != videoId {
            lastPublishedVideoId = videoId
            postNowPlayingSnapshot(snapshot)
        } else {
            postStateChangeSnapshot(snapshot)
        }
    }

    private func handleProgressTick(
        videoId: String,
        cpn: String,
        position: TimeInterval,
        duration: TimeInterval,
        isPlaying: Bool
    ) {
        guard isPlaying, duration > 0 else { return }
        let now = Date()
        let isNewVideo = lastPublishedVideoId != videoId
        guard isNewVideo || now.timeIntervalSince(lastProgressBroadcastAt) >= progressBroadcastInterval else {
            return
        }
        syncRemoteContext(for: videoId)
        lastProgressBroadcastAt = now
        let snapshot = makeSnapshot(
            videoId: videoId,
            cpn: cpn,
            position: position,
            duration: duration,
            state: .playing
        )
        if isNewVideo {
            lastPublishedVideoId = videoId
            postNowPlayingSnapshot(snapshot)
        } else {
            postStateChangeSnapshot(snapshot)
        }
    }

    // MARK: - Snapshot & Posting Helpers

    func currentPlaybackSnapshot() -> LoungePlaybackSnapshot {
        guard let player = activePlayer, let videoId = player.currentVideoId, !videoId.isEmpty else {
            return .idle
        }
        let state: LoungePlaybackState
        if player.videoEnded {
            state = .ended
        } else if player.isLoading {
            state = .buffering
        } else if player.isPlaying {
            state = .playing
        } else {
            state = .paused
        }
        return makeSnapshot(
            videoId: videoId,
            cpn: player.currentCPN,
            position: player.currentTime,
            duration: player.duration,
            state: state
        )
    }

    private func makeSnapshot(
        videoId: String,
        cpn: String,
        position: TimeInterval,
        duration: TimeInterval,
        state: LoungePlaybackState
    ) -> LoungePlaybackSnapshot {
        let includeRemoteMeta = (remoteContextVideoId == videoId)
        return LoungePlaybackSnapshot(
            videoId: videoId,
            currentTime: position,
            duration: duration,
            state: state,
            cpn: cpn.isEmpty ? nil : cpn,
            ctt: includeRemoteMeta ? remoteCTT : nil,
            listId: includeRemoteMeta ? remoteListId : nil,
            currentIndex: includeRemoteMeta ? remoteCurrentIndex : nil,
            hasPrevious: activePlayer?.hasPrevious ?? false,
            hasNext: activePlayer?.hasNext ?? false,
            playbackSpeed: activePlayer?.currentPlaybackSpeed ?? 1.0,
            volume: activePlayer?.remoteVolume ?? 100,
            muted: activePlayer?.isRemoteMuted ?? false
        )
    }

    /// Preserves remote playlist metadata (`listId`, `ctt`, `currentIndex`) while advancing
    /// through a remote-populated `CurrentQueueStore` queue, and clears it once playback moves
    /// to an unrelated video.
    private func syncRemoteContext(for videoId: String) {
        if remoteContextVideoId == videoId {
            return
        }
        if remoteListId != nil,
            activePlayer?.currentPlaylistId == CurrentQueueStore.playlistID
        {
            remoteContextVideoId = videoId
            remoteCurrentIndex = activePlayer?.currentPlaylistIndex
            return
        }
        clearRemotePlaylistContext()
    }

    func clearRemotePlaylistContext() {
        remoteListId = nil
        remoteCTT = nil
        remoteCurrentIndex = nil
        remoteContextVideoId = nil
    }

    func postNowPlayingSnapshot(
        _ snapshot: LoungePlaybackSnapshot,
        on explicitSession: LoungeBindSession? = nil
    ) {
        postFields(LoungeWireBuilder.nowPlayingFields(snapshot: snapshot), on: explicitSession)
    }

    func postStateChangeSnapshot(
        _ snapshot: LoungePlaybackSnapshot,
        on explicitSession: LoungeBindSession? = nil
    ) {
        postFields(LoungeWireBuilder.onStateChangeFields(snapshot: snapshot), on: explicitSession)
    }

    func postFields(
        _ fields: [(String, String)],
        on explicitSession: LoungeBindSession? = nil
    ) {
        guard let session = explicitSession ?? activeSession else { return }
        outboxContinuation.yield(OutboxEntry(fields: fields, session: session))
    }
}
