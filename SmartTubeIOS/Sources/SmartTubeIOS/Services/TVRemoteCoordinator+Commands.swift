import Foundation
import SmartTubeIOSCore

// MARK: - Incoming Lounge Commands

extension TVRemoteCoordinator {

    /// Processes a single command received from YouTube Lounge. Exposed `internal` for unit tests.
    func handleIncomingCommand(_ command: LoungeCommand, session: LoungeBindSession?) async {
        if handleSessionAndPresenceCommand(command, session: session) {
            return
        }
        if handleTransportCommand(command, session: session) {
            return
        }
        await handleQueueCommand(command)
    }

    private func handleSessionAndPresenceCommand(
        _ command: LoungeCommand,
        session: LoungeBindSession?
    ) -> Bool {
        switch command {
        case .noop, .sessionId, .gSessionId, .unknown:
            return true
        case .getDiscoveryDeviceId:
            if let session {
                postFields(
                    LoungeWireBuilder.discoveryDeviceIdFields(deviceId: session.identity.deviceId),
                    on: session
                )
            }
            return true
        case .loungeStatus(let remotes, _):
            connectedRemotes = remotes
            return true
        case .remoteConnected(let device):
            handleRemoteConnected(device, session: session)
            return true
        case .remoteDisconnected(let device):
            connectedRemotes.removeAll { $0.id == device.id }
            tvRemoteLog.notice("Remote disconnected: \(device.name, privacy: .public)")
            return true
        case .getNowPlaying:
            postNowPlayingSnapshot(currentPlaybackSnapshot(), on: session)
            return true
        case .getVolume:
            let snapshot = currentPlaybackSnapshot()
            postFields(
                LoungeWireBuilder.onVolumeChangedFields(volume: snapshot.volume, muted: snapshot.muted),
                on: session
            )
            return true
        default:
            return false
        }
    }

    private func handleRemoteConnected(_ device: LoungeRemoteDevice, session: LoungeBindSession?) {
        if !connectedRemotes.contains(where: { $0.id == device.id }) {
            connectedRemotes.append(device)
        }
        tvRemoteLog.notice("Remote connected: \(device.name, privacy: .public)")
        let snapshot = currentPlaybackSnapshot()
        postNowPlayingSnapshot(snapshot, on: session)
        postFields(
            LoungeWireBuilder.onVolumeChangedFields(volume: snapshot.volume, muted: snapshot.muted),
            on: session
        )
        postFields(
            LoungeWireBuilder.onHasPreviousNextChangedFields(
                hasPrevious: snapshot.hasPrevious,
                hasNext: snapshot.hasNext
            ),
            on: session
        )
    }

    private func handleTransportCommand(
        _ command: LoungeCommand,
        session: LoungeBindSession?
    ) -> Bool {
        switch command {
        case .setVolume(let volume, let delta):
            let currentVol = activePlayer?.remoteVolume ?? 100
            let target: Int
            if let volume {
                target = min(max(volume, 0), 100)
            } else if let delta {
                target = min(max(currentVol + delta, 0), 100)
            } else {
                target = currentVol
            }
            activePlayer?.setVolumeForTVRemote(target)
            postFields(
                LoungeWireBuilder.onVolumeChangedFields(
                    volume: target,
                    muted: activePlayer?.isRemoteMuted ?? (target == 0)
                ),
                on: session
            )
            return true
        case .setPlaybackSpeed(let speed):
            activePlayer?.setPlaybackSpeedForTVRemote(speed)
            postFields(LoungeWireBuilder.onPlaybackSpeedChangedFields(speed: speed), on: session)
            return true
        case .play:
            activePlayer?.playForTVRemote()
            return true
        case .pause:
            activePlayer?.pauseForTVRemote()
            return true
        case .seekTo(let seconds):
            activePlayer?.seekForTVRemote(to: seconds)
            return true
        case .next:
            activePlayer?.playNextForTVRemote()
            return true
        case .previous:
            activePlayer?.playPreviousForTVRemote()
            return true
        case .stopVideo:
            activePlayer?.stopForTVRemote()
            activePlayerDismiss?()
            presentedRemotePlayback = nil
            clearRemotePlaylistContext()
            lastPublishedVideoId = nil
            postNowPlayingSnapshot(.idle, on: session)
            return true
        default:
            return false
        }
    }

    private func handleQueueCommand(_ command: LoungeCommand) async {
        switch command {
        case .setPlaylist(let videoId, let videoIds, let listId, let currentIndex, let currentTime, let ctt):
            await handleSetPlaylist(
                videoId: videoId,
                videoIds: videoIds,
                listId: listId,
                currentIndex: currentIndex,
                currentTime: currentTime,
                ctt: ctt
            )
        case .updatePlaylist(let videoIds, let listId):
            if let listId { remoteListId = listId }
            if videoIds.isEmpty {
                await queueStore.clear()
            } else {
                let videos = videoIds.map { Video(id: $0, title: "", channelTitle: "") }
                await queueStore.replaceAll(with: videos)
            }
            await syncActivePlayerQueueState()
        case .addVideo(let videoId):
            await handleQueueAppend(videoId: videoId, insertNext: false)
        case .insertVideo(let videoId):
            await handleQueueAppend(videoId: videoId, insertNext: true)
        case .removeVideo(let videoId):
            let current = await queueStore.videos
            if let idx = current.firstIndex(where: { $0.id == videoId }) {
                await queueStore.remove(at: idx)
            }
            await syncActivePlayerQueueState()
        case .clearPlaylist:
            await queueStore.clear()
            remoteListId = nil
            remoteCurrentIndex = nil
            await syncActivePlayerQueueState()
        default:
            break
        }
    }

    private func handleSetPlaylist(
        videoId: String?,
        videoIds: [String],
        listId: String?,
        currentIndex: Int?,
        currentTime: TimeInterval?,
        ctt: String?
    ) async {
        let resolvedVideoId: String?
        if let videoId, !videoId.isEmpty {
            resolvedVideoId = videoId
        } else if !videoIds.isEmpty {
            let idx = min(max(currentIndex ?? 0, 0), videoIds.count - 1)
            resolvedVideoId = videoIds[idx]
        } else {
            resolvedVideoId = nil
        }
        guard let targetId = resolvedVideoId else { return }

        remoteListId = listId
        remoteCTT = ctt
        remoteContextVideoId = targetId

        let (targetVideo, resolvedIndex, queueCount) = await populateQueueForSetPlaylist(
            targetId: targetId,
            videoIds: videoIds,
            currentIndex: currentIndex
        )
        remoteCurrentIndex = resolvedIndex

        tvRemoteLog.notice(
            "Remote setPlaylist: videoId=\(targetId, privacy: .public) start=\(currentTime.map { Int($0) } ?? -1)s queueCount=\(queueCount)"
        )

        if let player = activePlayer {
            if player.currentVideoId == targetId, !player.videoEnded {
                player.attachCurrentVideoToQueueIfNeeded(
                    index: resolvedIndex,
                    hasNext: resolvedIndex + 1 < queueCount
                )
                if let start = currentTime, abs(start - player.currentTime) > 2.0 {
                    player.seekForTVRemote(to: start)
                }
            } else {
                player.loadRemoteVideo(targetVideo, startPosition: currentTime)
            }
        } else {
            presentedRemotePlayback = RemotePlaybackRequest(
                video: targetVideo,
                startPosition: currentTime
            )
        }
    }

    private func populateQueueForSetPlaylist(
        targetId: String,
        videoIds: [String],
        currentIndex: Int?
    ) async -> (video: Video, index: Int, count: Int) {
        if videoIds.count > 1 {
            let stubs = videoIds.map { Video(id: $0, title: "", channelTitle: "") }
            await queueStore.replaceAll(with: stubs)
            let resolvedIndex: Int
            if let idx = currentIndex, idx >= 0, idx < videoIds.count {
                resolvedIndex = idx
            } else if let idx = videoIds.firstIndex(of: targetId) {
                resolvedIndex = idx
            } else {
                resolvedIndex = 0
            }
            let targetVideo =
                await queueStore.videoAt(index: resolvedIndex)
                ?? Video(id: targetId, title: "", channelTitle: "")
            return (targetVideo, resolvedIndex, videoIds.count)
        }
        let stub = Video(id: targetId, title: "", channelTitle: "")
        await queueStore.replaceAll(with: [stub])
        let targetVideo = await queueStore.videoAt(index: 0) ?? stub
        return (targetVideo, 0, 1)
    }

    private func handleQueueAppend(videoId: String, insertNext: Bool) async {
        let stub = Video(id: videoId, title: "", channelTitle: "")
        let existing = await queueStore.videos
        let playerAttachedToQueue = activePlayer?.currentPlaylistId == CurrentQueueStore.playlistID
        if (existing.isEmpty || !playerAttachedToQueue), let activeId = activePlayer?.currentVideoId {
            let currentStub = Video(id: activeId, title: "", channelTitle: "")
            await queueStore.replaceAll(with: [currentStub, stub])
            await syncActivePlayerQueueState()
            return
        }
        if insertNext {
            let afterIdx = activePlayer?.currentPlaylistIndex ?? remoteCurrentIndex ?? 0
            await queueStore.insertNext(stub, afterIndex: afterIdx)
        } else {
            await queueStore.append(stub)
        }
        await syncActivePlayerQueueState()
    }

    /// Reconciles `remoteCurrentIndex` and `activePlayer`'s queue attachment after any
    /// queue mutation (`updatePlaylist`, `addVideo`, `insertVideo`, `removeVideo`, `clearPlaylist`).
    private func syncActivePlayerQueueState() async {
        let videos = await queueStore.videos
        guard let activeId = activePlayer?.currentVideoId else {
            if videos.isEmpty { remoteCurrentIndex = nil }
            return
        }
        if let idx = videos.firstIndex(where: { $0.id == activeId }) {
            remoteCurrentIndex = idx
            activePlayer?.attachCurrentVideoToQueueIfNeeded(index: idx, hasNext: idx + 1 < videos.count)
        } else {
            remoteCurrentIndex = nil
            activePlayer?.detachCurrentVideoFromQueue()
        }
    }
}
