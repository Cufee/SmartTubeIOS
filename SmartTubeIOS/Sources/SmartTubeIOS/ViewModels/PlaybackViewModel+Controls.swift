import AVFoundation
import SmartTubeIOSCore
import os

#if canImport(UIKit)
import MediaPlayer
#endif

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Transport Controls & Scrubbing

extension PlaybackViewModel {

    public func togglePlayPause() {
        playerLog.debug(
            "[controls] togglePlayPause — videoEnded=\(self.videoEnded) isPlaying=\(self.isPlaying) rate=\(self.player.rate)"
        )
        if videoEnded {
            videoEnded = false
            seek(to: 0)
            player.rate = Float(settings.playbackSpeed)
            isPlaying = true
            showControls()
            #if canImport(UIKit)
            updateNowPlayingPlayback()
            #endif
            return
        }
        if isPlaying {
            // Update isPlaying before player.pause() so rateObserver never treats
            // a user-initiated pause as an unexpected external stall.
            isPlaying = false
            player.pause()
            checkpointOnPause()
        } else {
            player.rate = Float(settings.playbackSpeed)
            isPlaying = true
        }
        showControls()
        #if canImport(UIKit)
        updateNowPlayingPlayback()
        #endif
    }

    #if os(tvOS)
    /// Correlates a physical Apple TV Play/Pause toggle one-for-one across UIKit
    /// (`UIPress.PressType.playPause`) and `MPRemoteCommandCenter` using the event
    /// receipt timestamps (not async Task execution time).
    ///
    /// When a cross-channel toggle arrives within `tvPlayPauseDedupWindow` of a
    /// pending toggle from the other channel, the echo is absorbed and the pending
    /// correlation is cleared so subsequent real presses are unaffected. Same-source
    /// repeats are never suppressed.
    func shouldProcessTVToggle(
        from source: TVPlayPauseSource,
        eventTime: ContinuousClock.Instant = .now
    ) -> Bool {
        if let pending = pendingTVToggleEcho, pending.source != source {
            let delta = eventTime >= pending.time ? eventTime - pending.time : pending.time - eventTime
            if delta < Self.tvPlayPauseDedupWindow {
                pendingTVToggleEcho = nil
                playerLog.debug(
                    "[controls] absorbing cross-channel Play/Pause toggle echo from \(String(describing: source))")
                return false
            }
        }
        pendingTVToggleEcho = (source, eventTime)
        return true
    }

    /// Handles a physical Siri Remote / keyboard `.playPause` UIPress event on tvOS.
    public func handleTVPlayPausePress(eventTime: ContinuousClock.Instant = .now) {
        guard shouldProcessTVToggle(from: .uiPress, eventTime: eventTime) else { return }
        togglePlayPause()
    }
    #endif

    #if canImport(UIKit)
    /// Returns true if `generation` still matches the active remote command binding.
    func isRemoteCommandGenerationCurrent(_ generation: Int) -> Bool {
        remoteCommandGeneration == generation
    }

    /// Runs a queued `MPRemoteCommandCenter` action only if the command binding
    /// that scheduled it has not been invalidated by `suspend()`, `stop()`, or a
    /// newer `setupRemoteCommandCenter()` call.
    func runIfRemoteCommandCurrent(_ generation: Int, _ action: () -> Void) {
        guard isRemoteCommandGenerationCurrent(generation) else {
            playerLog.debug("[controls] dropping stale remote command for generation=\(generation)")
            return
        }
        action()
    }

    /// Explicit Play command from `MPRemoteCommandCenter` (HDMI-CEC, iPhone Remote,
    /// Control Center, AirPods). Always honored as an idempotent state transition.
    func playFromRemote() {
        #if os(tvOS)
        pendingTVToggleEcho = nil
        if videoEnded {
            videoEnded = false
            seek(to: 0)
        }
        #endif
        player.rate = Float(settings.playbackSpeed)
        isPlaying = true
        #if os(tvOS)
        showControls()
        #endif
        updateNowPlayingPlayback()
    }

    /// Explicit Pause command from `MPRemoteCommandCenter`. Always honored as an
    /// idempotent state transition.
    func pauseFromRemote() {
        #if os(tvOS)
        pendingTVToggleEcho = nil
        #endif
        isPlaying = false
        player.pause()
        checkpointOnPause()
        #if os(tvOS)
        showControls()
        #endif
        updateNowPlayingPlayback()
    }

    func togglePlayPauseFromRemote(eventTime: ContinuousClock.Instant = .now) {
        #if os(tvOS)
        guard shouldProcessTVToggle(from: .remoteCommandCenter, eventTime: eventTime) else { return }
        #endif
        togglePlayPause()
    }
    #endif

    // MARK: - Scrubbing (slider drag)

    /// Called when the user starts dragging the progress slider.
    public func beginScrubbing() {
        // Guard against the spurious onEditingChanged(true) that SwiftUI's Slider
        // fires right after commitScrub() triggers a binding re-evaluation.
        let sinceCommit = Date.now.timeIntervalSince(lastCommitScrubTime)
        guard sinceCommit > 0.5 else {
            playerLog.debug(
                "[scrub] beginScrubbing IGNORED (spurious, \(String(format: "%.3f", sinceCommit))s since commit — threshold=0.5s)"
            )
            return
        }
        playerLog.debug(
            "[scrub] beginScrubbing at \(String(format: "%.1f", self.currentTime))s — sinceCommit=\(String(format: "%.3f", sinceCommit))s isScrubbing=\(self.isScrubbing) controlsVisible=\(self.controlsVisible)"
        )
        seekDebounceTask?.cancel()
        isScrubbing = true
        scrubTime = currentTime
        playerLog.debug("[scrub] beginScrubbing done — isScrubbing=\(self.isScrubbing)")
    }

    /// Called on every incremental slider position update while dragging.
    /// Only updates the local `scrubTime` — does NOT seek AVPlayer, preventing
    /// rapid-seek stalls. Seeking happens only on `commitScrub`.
    public func updateScrub(to time: TimeInterval) {
        scrubTime = time
    }

    /// Called when the user releases the slider. Issues a single precise seek.
    public func commitScrub() {
        // SwiftUI's Slider fires onEditingChanged(false) on initialization (when the
        // view first renders), before the user has ever touched it. Guard here so that
        // spurious call doesn't (a) call showControls() at load time, or (b) poison
        // lastCommitScrubTime and block the user's first real scrub attempt via the
        // debounce guard in beginScrubbing().
        guard isScrubbing else { return }
        seekDebounceTask?.cancel()  // release-seek supersedes any pending debounce
        let target = scrubTime
        playerLog.debug(
            "[scrub] commitScrub to \(String(format: "%.1f", target))s — isScrubbing=\(self.isScrubbing) controlsVisible=\(self.controlsVisible)"
        )
        lastCommitScrubTime = .now
        isScrubbing = false
        seek(to: target)
        showControls()
        playerLog.debug(
            "[scrub] commitScrub done — isScrubbing=\(self.isScrubbing) controlsVisible=\(self.controlsVisible)")
    }

    /// Flushes the active watchtime segment to YouTube's native stats API when
    /// playback pauses so progress is saved immediately even if the TV later sleeps.
    func checkpointOnPause() {
        guard settings.historyState == .enabled, duration > 0 else { return }
        let cpn = currentCPN
        let pos = currentTime
        let dur = duration
        Task {
            guard self.currentCPN == cpn else { return }
            await self.tracker.checkpoint(position: pos, duration: dur)
        }
    }

    /// Issues a seek to the given time. Does NOT show controls — callers that
    /// want the overlay to appear (user-initiated gestures) must call
    /// `showControls()` themselves after this.
    public func seek(to time: TimeInterval) {
        let clampedTime = max(0, duration > 0 ? min(time, duration) : time)
        let fromPosition = currentTime
        if videoEnded, duration <= 0 || clampedTime < duration {
            videoEnded = false
        }
        if settings.historyState == .enabled, duration > 0 {
            let cpn = currentCPN
            let dur = duration
            Task {
                guard self.currentCPN == cpn else { return }
                await self.tracker.recordSeek(to: clampedTime, from: fromPosition, duration: dur)
            }
        }
        // If a remote `seekTo` arrives before the AVPlayerItem finishes loading,
        // retain the requested target so `.readyToPlay` seeks there once ready.
        // Gate solely on `.readyToPlay` (not `isLoading`) because `.readyToPlay`
        // handlers invoke `seek(to:)` for resume/startPosition before clearing `isLoading`.
        if player.currentItem?.status != .readyToPlay {
            savedPositionToRestore = clampedTime
            currentTime = clampedTime
            return
        }
        // Update `currentTime` synchronously before `player.seek` completes so
        // `.videoReady` fired immediately after a `.readyToPlay` restore seek
        // reports the requested start position rather than 0.
        currentTime = clampedTime
        player.seek(
            to: CMTime(seconds: clampedTime, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentTime = clampedTime
                if finished, let videoId = self.currentVideo?.id {
                    self.onTVRemotePlaybackEvent?(
                        .didSeek(
                            videoId: videoId,
                            cpn: self.currentCPN,
                            position: clampedTime,
                            duration: self.duration,
                            isPlaying: self.isPlaying
                        )
                    )
                }
            }
        }
    }

    public func seekRelative(seconds: TimeInterval) {
        seek(to: max(0, currentTime + seconds))
        showControls()
    }

    public func setPlaybackSpeed(_ speed: Double) {
        // Setting player.rate to a non-zero value on a paused AVPlayer restarts
        // playback — only apply the rate while actively playing.
        if isPlaying {
            player.rate = Float(speed)
        }
        onTVRemotePlaybackEvent?(.speedChanged(speed))
    }

    /// Called when the user begins a long-press on the video surface (controls hidden).
    /// Temporarily boosts playback to 2× until `endHoldSpeed()` is called.
    public func beginHoldSpeed() {
        guard isPlaying, !isHoldingToSpeed else { return }
        isHoldingToSpeed = true
        player.rate = 2.0
        playerLog.notice("[hold-speed] began — boosting to 2×")
    }

    /// Called when the user lifts their finger after a long-press speed boost.
    /// Restores playback to the configured speed.
    public func endHoldSpeed() {
        guard isHoldingToSpeed else { return }
        isHoldingToSpeed = false
        if isPlaying {
            player.rate = Float(settings.playbackSpeed)
        }
        playerLog.notice("[hold-speed] ended — restored to \(self.settings.playbackSpeed)×")
    }
}
