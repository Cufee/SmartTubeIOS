#if os(tvOS)
import AVFoundation
import Foundation
import MediaPlayer
import Testing
import UIKit

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

@Suite("Apple TV Player Remote Buttons", .serialized)
@MainActor
struct TVRemoteButtonsTests {

    // MARK: - Back / Menu action routing

    @Test func backClosesPlayerWhenNoSubmenuIsOpen() {
        let action = PlayerView.tvBackAction(
            showMoreMenu: false,
            showQualityPicker: false,
            showSpeedPicker: false,
            showSleepTimerPicker: false,
            showCaptionPicker: false,
            showAudioTrackPicker: false,
            showDescriptionSheet: false,
            showCommentsSheet: false
        )
        #expect(action == .closePlayer)
    }

    @Test func backDismissesEachSubmenuInsteadOfClosingPlayer() {
        #expect(
            PlayerView.tvBackAction(
                showMoreMenu: true,
                showQualityPicker: false,
                showSpeedPicker: false,
                showSleepTimerPicker: false,
                showCaptionPicker: false,
                showAudioTrackPicker: false,
                showDescriptionSheet: false,
                showCommentsSheet: false
            ) == .dismissMoreMenu
        )
        #expect(
            PlayerView.tvBackAction(
                showMoreMenu: false,
                showQualityPicker: true,
                showSpeedPicker: false,
                showSleepTimerPicker: false,
                showCaptionPicker: false,
                showAudioTrackPicker: false,
                showDescriptionSheet: false,
                showCommentsSheet: false
            ) == .dismissQualityPicker
        )
        #expect(
            PlayerView.tvBackAction(
                showMoreMenu: false,
                showQualityPicker: false,
                showSpeedPicker: true,
                showSleepTimerPicker: false,
                showCaptionPicker: false,
                showAudioTrackPicker: false,
                showDescriptionSheet: false,
                showCommentsSheet: false
            ) == .dismissSpeedPicker
        )
        #expect(
            PlayerView.tvBackAction(
                showMoreMenu: false,
                showQualityPicker: false,
                showSpeedPicker: false,
                showSleepTimerPicker: true,
                showCaptionPicker: false,
                showAudioTrackPicker: false,
                showDescriptionSheet: false,
                showCommentsSheet: false
            ) == .dismissSleepTimerPicker
        )
        #expect(
            PlayerView.tvBackAction(
                showMoreMenu: false,
                showQualityPicker: false,
                showSpeedPicker: false,
                showSleepTimerPicker: false,
                showCaptionPicker: true,
                showAudioTrackPicker: false,
                showDescriptionSheet: false,
                showCommentsSheet: false
            ) == .dismissCaptionPicker
        )
        #expect(
            PlayerView.tvBackAction(
                showMoreMenu: false,
                showQualityPicker: false,
                showSpeedPicker: false,
                showSleepTimerPicker: false,
                showCaptionPicker: false,
                showAudioTrackPicker: true,
                showDescriptionSheet: false,
                showCommentsSheet: false
            ) == .dismissAudioTrackPicker
        )
        #expect(
            PlayerView.tvBackAction(
                showMoreMenu: false,
                showQualityPicker: false,
                showSpeedPicker: false,
                showSleepTimerPicker: false,
                showCaptionPicker: false,
                showAudioTrackPicker: false,
                showDescriptionSheet: true,
                showCommentsSheet: false
            ) == .dismissDescriptionSheet
        )
        #expect(
            PlayerView.tvBackAction(
                showMoreMenu: false,
                showQualityPicker: false,
                showSpeedPicker: false,
                showSleepTimerPicker: false,
                showCaptionPicker: false,
                showAudioTrackPicker: false,
                showDescriptionSheet: false,
                showCommentsSheet: true
            ) == .dismissCommentsSheet
        )
    }

    // MARK: - Play/Pause press & remote command coordination

    @Test func playPausePressTogglesPlaybackAndShowsControls() {
        let vm = PlaybackViewModel()
        vm.isPlaying = true
        vm.controlsVisible = false

        let t0 = ContinuousClock.now
        vm.handleTVPlayPausePress(eventTime: t0)
        #expect(vm.isPlaying == false)
        #expect(vm.controlsVisible == true)

        vm.handleTVPlayPausePress(eventTime: t0 + .milliseconds(50))
        #expect(vm.isPlaying == true)
    }

    @Test func crossChannelToggleEchoIsCorrelatedOneForOneUsingEventTime() {
        let vm = PlaybackViewModel()
        vm.isPlaying = true
        let t0 = ContinuousClock.now

        // UIPress arrives at t0; MPRemoteCommandCenter toggle echo captured at t0+40 ms is absorbed.
        vm.handleTVPlayPausePress(eventTime: t0)
        #expect(vm.isPlaying == false)

        vm.togglePlayPauseFromRemote(eventTime: t0 + .milliseconds(40))
        #expect(vm.isPlaying == false)
        #expect(vm.pendingTVToggleEcho == nil)

        // Because the echo was consumed 1-for-1, a genuine second remote toggle at t0+100 ms executes.
        vm.togglePlayPauseFromRemote(eventTime: t0 + .milliseconds(100))
        #expect(vm.isPlaying == true)

        // Reverse direction: MPRemoteCommandCenter toggle first, UIPress echo 30 ms later is absorbed.
        vm.handleTVPlayPausePress(eventTime: t0 + .milliseconds(130))
        #expect(vm.isPlaying == true)
        #expect(vm.pendingTVToggleEcho == nil)

        // At/after the 250 ms boundary, a cross-channel toggle is treated as a fresh press.
        vm.handleTVPlayPausePress(eventTime: t0 + .milliseconds(200))
        #expect(vm.isPlaying == false)
        vm.togglePlayPauseFromRemote(eventTime: t0 + .milliseconds(450))
        #expect(vm.isPlaying == true)
    }

    @Test func explicitRemotePlayAndPauseAreNeverDroppedByToggleDedup() {
        let vm = PlaybackViewModel()
        vm.isPlaying = true
        let t0 = ContinuousClock.now

        // User pauses with Siri Remote UIPress, then immediately receives explicit Play (e.g. HDMI-CEC).
        vm.handleTVPlayPausePress(eventTime: t0)
        #expect(vm.isPlaying == false)

        vm.playFromRemote()
        #expect(vm.isPlaying == true)
        #expect(vm.pendingTVToggleEcho == nil)

        // Explicit Pause immediately after UIPress play is also honored.
        vm.pauseFromRemote()
        #expect(vm.isPlaying == false)
    }

    @Test func sameChannelRapidPressesAreNotSuppressed() {
        let vm = PlaybackViewModel()
        vm.isPlaying = true
        let t0 = ContinuousClock.now

        vm.togglePlayPauseFromRemote(eventTime: t0)
        #expect(vm.isPlaying == false)

        vm.togglePlayPauseFromRemote(eventTime: t0 + .milliseconds(30))
        #expect(vm.isPlaying == true)
    }

    @Test func remotePlayAndPauseCommandsShowControlsAndHandleVideoEnded() {
        let vm = PlaybackViewModel()
        vm.videoEnded = true
        vm.isPlaying = false
        vm.controlsVisible = false

        vm.playFromRemote()
        #expect(vm.videoEnded == false)
        #expect(vm.isPlaying == true)
        #expect(vm.controlsVisible == true)

        vm.controlsVisible = false
        vm.pauseFromRemote()
        #expect(vm.isPlaying == false)
        #expect(vm.controlsVisible == true)
    }

    @Test func stopAndSuspendInvalidateStaleQueuedRemoteCommands() {
        let vm = PlaybackViewModel()
        vm.setupRemoteCommandCenter()
        let activeGen = vm.remoteCommandGeneration
        vm.isPlaying = true
        vm.handleTVPlayPausePress(eventTime: .now)
        #expect(vm.pendingTVToggleEcho != nil)

        // stop() bumps generation and clears pending toggle echo.
        vm.stop()
        #expect(vm.pendingTVToggleEcho == nil)
        #expect(vm.isRemoteCommandGenerationCurrent(activeGen) == false)

        // A queued MPRemoteCommandCenter callback captured before stop() is dropped.
        vm.runIfRemoteCommandCurrent(activeGen) { vm.playFromRemote() }
        #expect(vm.isPlaying == false)

        // Same invariant for suspend().
        vm.setupRemoteCommandCenter()
        let resumedGen = vm.remoteCommandGeneration
        vm.suspend()
        #expect(vm.isRemoteCommandGenerationCurrent(resumedGen) == false)
        vm.runIfRemoteCommandCurrent(resumedGen) { vm.playFromRemote() }
        #expect(vm.isPlaying == false)
    }

    @Test func rebindAfterSuspendRestoresRemoteCommandsWithoutStartingPlayback() {
        let vm = PlaybackViewModel()
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))
        vm.player.replaceCurrentItem(with: item)
        vm.setupRemoteCommandCenter()
        vm.isPlaying = false

        vm.suspend()
        let suspendedGen = vm.remoteCommandGeneration
        #expect(vm.wasPlayingBeforeSuspend == false)

        vm.rebindAfterSuspend()
        #expect(vm.remoteCommandGeneration != suspendedGen)
        #expect(vm.isPlaying == false)
        let center = MPRemoteCommandCenter.shared()
        #expect(center.playCommand.isEnabled == true)
        #expect(center.pauseCommand.isEnabled == true)
        #expect(center.togglePlayPauseCommand.isEnabled == true)

        vm.stop()
        vm.player.replaceCurrentItem(with: nil)
    }

    @Test func suppressControlsAutoHidePreventsTimerWhenSubmenuIsOpen() {
        let vm = PlaybackViewModel()
        vm.suppressControlsAutoHide = true
        vm.controlsVisible = false
        vm.controlsTimer = nil

        // Simulates MPRemoteCommandCenter-only Play/Pause while a submenu is open.
        vm.pauseFromRemote()
        #expect(vm.controlsVisible == true)
        #expect(vm.controlsTimer == nil)

        vm.suppressControlsAutoHide = false
    }

    // MARK: - Window-level Play/Pause recognizer

    @Test func playPauseOverlayFailsClosedWithoutOwningVCAndRespectsHierarchy() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let detachedHost = UIView()
        let overlay = TVRemotePlayPauseOverlay(isEnabled: true, onPlayPause: {})
        let coordinator = overlay.makeCoordinator()

        coordinator.attach(to: window, hostView: detachedHost)

        let recognizer = coordinator.recognizer
        #expect(recognizer != nil)
        #expect(recognizer?.view === window)
        #expect(recognizer?.allowedPressTypes == [NSNumber(value: UIPress.PressType.playPause.rawValue)])
        #expect(recognizer?.allowedTouchTypes.isEmpty == true)
        #expect(recognizer?.isEnabled == true)

        if let recognizer {
            // Detached host view (no owning VC) must fail closed.
            #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == false)

            // Attached to the active root VC inside a navigation stack → begins.
            let playerVC = UIViewController()
            let nav = UINavigationController(rootViewController: playerVC)
            window.rootViewController = nav
            playerVC.view.addSubview(detachedHost)
            #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == true)

            // Disabled overlay → does not begin.
            coordinator.parent = TVRemotePlayPauseOverlay(isEnabled: false, onPlayPause: {})
            #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == false)
            coordinator.parent = TVRemotePlayPauseOverlay(isEnabled: true, onPlayPause: {})

            // Another VC pushed on top (e.g. ChannelView) → does not begin.
            let channelVC = UIViewController()
            nav.pushViewController(channelVC, animated: false)
            #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == false)
        }

        coordinator.detach()
        #expect(coordinator.recognizer == nil)
        #expect(window.gestureRecognizers?.contains(where: { $0 === recognizer }) != true)
    }
}
#endif
