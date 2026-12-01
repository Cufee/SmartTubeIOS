import SmartTubeIOSCore
import SwiftUI

// MARK: - PlaylistView
//
// Shows the videos inside a user playlist.
// Mirrors the Android `PlaylistFragment`.

public struct PlaylistView: View {
    public let playlistId: String
    public let playlistTitle: String
    public let isRootTab: Bool

    @Environment(AuthService.self) private var auth
    @Environment(SettingsStore.self) private var store
    @Environment(\.innerTubeAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isLandscapeLayout) private var isLandscapeLayout
    @State private var vm: PlaylistViewModel
    @State private var selectedVideo: Video?
    @State private var channelDestination: ChannelDestination?
    @State private var showSignIn = false
    @State private var reloadTrigger = 0
    @State private var handledReloadTrigger = 0
    @State private var isResolvingAuth = false
    #if os(iOS)
    @Environment(PlayerRouter.self) private var playerRouter
    #endif

    public init(playlistId: String, playlistTitle: String, api: InnerTubeAPI, isRootTab: Bool = false) {
        self.playlistId = playlistId
        self.playlistTitle = playlistTitle
        self.isRootTab = isRootTab
        _vm = State(initialValue: PlaylistViewModel(api: api))
    }

    private var requiresSignIn: Bool {
        !auth.isSignedIn && (playlistId == "WL" || playlistId == "LL")
    }

    private var hasMatchingSessionCache: Bool {
        playlistId == CurrentQueueStore.playlistID || vm.loadedAccountIdentity == auth.accountIdentity
    }

    private struct LoadKey: Equatable {
        let playlistId: String
        let accountIdentity: String
        let isSignedIn: Bool
        let reloadTrigger: Int
    }

    public var body: some View {
        VStack(spacing: 0) {
            #if os(iOS) || os(tvOS)
            if isRootTab {
                rootHeaderBar
                #if os(iOS)
                Divider()
                #endif
            }
            #endif

            Group {
                if requiresSignIn {
                    signInPrompt
                } else if !hasMatchingSessionCache
                    || (vm.videos.isEmpty && (vm.isLoading || !vm.hasLoaded || isResolvingAuth))
                {
                    ProgressView("Loading…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if vm.videos.isEmpty {
                    emptyState
                } else {
                    content
                }
            }
        }
        #if os(iOS) || os(tvOS)
        .toolbar(isRootTab ? .hidden : .automatic, for: .navigationBar)
        .navigationTitle(isRootTab ? "" : playlistTitle)
        #else
        .navigationTitle(playlistTitle)
        #endif
        .toolbar {
            if playlistId == CurrentQueueStore.playlistID {
                #if os(iOS) || os(tvOS)
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        Task {
                            await CurrentQueueStore.shared.clear()
                            dismiss()
                        }
                    } label: {
                        Label("Clear Queue", systemImage: "trash")
                    }
                }
                #else
                ToolbarItem {
                    Button(role: .destructive) {
                        Task {
                            await CurrentQueueStore.shared.clear()
                            dismiss()
                        }
                    } label: {
                        Label("Clear Queue", systemImage: "trash")
                    }
                }
                #endif
            }
            #if os(macOS)
            if playlistId != CurrentQueueStore.playlistID && isRootTab {
                ToolbarItem {
                    Button {
                        reloadTrigger += 1
                    } label: {
                        Label("Refresh", systemImage: AppSymbol.refresh)
                    }
                    .disabled(requiresSignIn)
                }
            }
            #endif
        }
        .task(
            id: LoadKey(
                playlistId: playlistId,
                accountIdentity: auth.accountIdentity,
                isSignedIn: auth.isSignedIn,
                reloadTrigger: reloadTrigger
            )
        ) {
            let isExplicitRefresh = reloadTrigger != handledReloadTrigger
            handledReloadTrigger = reloadTrigger
            await performLoad(refresh: isExplicitRefresh)
        }
        #if !os(iOS)
        .navigationDestination(item: $selectedVideo) { video in
            PlayerView(video: video, api: api)
        }
        #endif
        .navigationDestination(item: $channelDestination) { dest in
            ChannelView(channelId: dest.channelId)
        }
        .sheet(isPresented: $showSignIn) {
            SignInView()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openChannel)) { note in
            guard let channelId = note.userInfo?["channelId"] as? String, !channelId.isEmpty else { return }
            channelDestination = ChannelDestination(channelId: channelId)
        }
        .alert("Error", isPresented: .constant(vm.error != nil), presenting: vm.error) { _ in
            Button("Retry") { reloadTrigger += 1 }
            Button("Dismiss", role: .cancel) { vm.error = nil }
        } message: { err in
            Text(err.localizedDescription)
        }
    }

    private func performLoad(refresh: Bool) async {
        let identity = auth.accountIdentity
        if requiresSignIn {
            vm.clear()
            return
        }
        if playlistId == CurrentQueueStore.playlistID {
            await vm.syncSessionAndLoad(
                token: nil, accountIdentity: identity, playlistId: playlistId, refresh: refresh
            )
            await vm.waitForCurrentLoad()
            return
        }
        // Invalidate stale videos from another account/channel before suspending on token resolution.
        vm.invalidateIfAccountChanged(identity)
        let resolvedToken: String?
        let targetIdentity: String
        if auth.isSignedIn {
            isResolvingAuth = true
            defer { isResolvingAuth = false }
            do {
                resolvedToken = try await auth.validAccessToken()
                guard !Task.isCancelled, auth.accountIdentity == identity else { return }
                targetIdentity = identity
            } catch {
                guard !Task.isCancelled else { return }
                if !auth.isSignedIn {
                    // Permanent refresh failure signed the user out.
                    if requiresSignIn {
                        vm.clear()
                        return
                    }
                    resolvedToken = nil
                    targetIdentity = auth.accountIdentity
                } else {
                    guard auth.accountIdentity == identity else { return }
                    vm.failLoad(error: error, accountIdentity: identity, playlistId: playlistId)
                    return
                }
            }
        } else {
            resolvedToken = nil
            targetIdentity = identity
        }
        guard !Task.isCancelled, auth.accountIdentity == targetIdentity else { return }
        await vm.syncSessionAndLoad(
            token: resolvedToken,
            accountIdentity: targetIdentity,
            playlistId: playlistId,
            refresh: refresh
        )
        await vm.waitForCurrentLoad()
    }

    private func playVideo(_ video: Video) {
        let captured = displayVideos
        let startIdx = captured.firstIndex(where: { $0.id == video.id }) ?? 0
        Task { @MainActor in
            await CurrentQueueStore.shared.replaceAll(with: captured)
            let toPlay = await CurrentQueueStore.shared.videoAt(index: startIdx) ?? video
            #if os(iOS)
            playerRouter.open(video: toPlay, api: api)
            #else
            selectedVideo = toPlay
            #endif
        }
    }

    #if os(iOS) || os(tvOS)
    private var rootHeaderBar: some View {
        HStack {
            Text(playlistTitle.isEmpty ? playlistId : playlistTitle)
                #if os(tvOS)
            .font(.title3.weight(.semibold))
                #else
            .font(.headline)
                #endif
                .lineLimit(1)
            Spacer()
            Button {
                reloadTrigger += 1
            } label: {
                #if os(tvOS)
                Label("Refresh", systemImage: AppSymbol.refresh)
                    .font(.callout)
                #else
                Image(systemName: AppSymbol.refresh)
                #endif
            }
            .disabled(requiresSignIn)
            .accessibilityLabel("Refresh")
            .accessibilityIdentifier("home.playlistRefreshButton")
        }
        #if os(tvOS)
        .padding(.horizontal, 48)
        .padding(.vertical, 12)
        .focusSection()
        #else
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        #endif
    }
    #endif

    private var content: some View {
        ScrollView {
            if store.settings.compactThumbnails {
                LazyVStack(spacing: 0) {
                    ForEach(displayVideos) { video in
                        #if os(tvOS)
                        VideoCardView(
                            video: video, compact: true, currentPlaylistId: playlistId,
                            onSelect: { playVideo(video) }
                        )
                        .padding(.horizontal)
                        .padding(.vertical, 6)
                        .accessibilityIdentifier("video.card.\(video.id)")
                        .onAppear { vm.loadMoreIfNeeded(lastVideo: video) }
                        #else
                        VideoCardView(video: video, compact: true, currentPlaylistId: playlistId)
                            .padding(.horizontal)
                            .padding(.vertical, 6)
                            .accessibilityIdentifier("video.card.\(video.id)")
                            .onTapGesture { playVideo(video) }
                            .onAppear { vm.loadMoreIfNeeded(lastVideo: video) }
                        #endif
                        Divider().padding(.horizontal)
                    }
                    if vm.isLoading {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    }
                }
            } else {
                #if os(tvOS)
                let columnCount = 4
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(stride(from: 0, to: displayVideos.count, by: columnCount)), id: \.self) { startIdx in
                        let rowVideos = Array(
                            displayVideos[startIdx..<min(startIdx + columnCount, displayVideos.count)])
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(rowVideos) { video in
                                VideoCardView(
                                    video: video, compact: false, currentPlaylistId: playlistId,
                                    onSelect: { playVideo(video) }
                                )
                                .frame(maxWidth: .infinity)
                                .accessibilityIdentifier("video.card.\(video.id)")
                            }
                            let remainder = columnCount - rowVideos.count
                            if remainder > 0 {
                                ForEach(0..<remainder, id: \.self) { _ in
                                    Color.clear.frame(maxWidth: .infinity)
                                }
                            }
                        }
                        .onAppear {
                            if let last = rowVideos.last { vm.loadMoreIfNeeded(lastVideo: last) }
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                #else
                LazyVGrid(
                    columns: videoGridColumns(store.settings, landscape: isLandscapeLayout),
                    spacing: videoGridRowSpacing
                ) {
                    ForEach(displayVideos) { video in
                        VideoCardView(video: video, compact: false, currentPlaylistId: playlistId)
                            .accessibilityIdentifier("video.card.\(video.id)")
                            .onTapGesture { playVideo(video) }
                            .onAppear { vm.loadMoreIfNeeded(lastVideo: video) }
                    }
                }
                .id(isLandscapeLayout)  // reset on column-count change — see VideoGridSection (#82)
                .padding(.horizontal)
                .padding(.vertical, 8)
                #endif
                if vm.isLoading {
                    ProgressView().frame(maxWidth: .infinity).padding()
                }
            }
        }
        .accessibilityIdentifier("playlistView.feed")
        .refreshable { await performLoad(refresh: true) }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private var displayVideos: [Video] {
        vm.videos.filter { !store.settings.hideShorts || !$0.isShort }
    }

    private var signInPrompt: some View {
        VStack(spacing: 16) {
            Image(systemName: AppSymbol.personCircleQuestion)
                .font(.system(size: 60))
                .foregroundStyle(.secondary)
            Text("Sign in to see \(playlistTitle.isEmpty ? "this playlist" : playlistTitle)")
                .font(.headline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Sign In") { showSignIn = true }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: AppSymbol.stackLayers)
                .font(.system(size: 60))
                .foregroundStyle(.secondary)
            Text("No videos in this playlist")
                .font(.headline)
                .foregroundStyle(.secondary)
            if isRootTab {
                HStack(spacing: 16) {
                    Button("Refresh") { reloadTrigger += 1 }
                        .buttonStyle(.borderedProminent)
                        .disabled(requiresSignIn)
                    if !auth.isSignedIn {
                        Button("Sign In") { showSignIn = true }
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
