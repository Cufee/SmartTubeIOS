import SmartTubeIOSCore
import SwiftUI

// MARK: - HomePageSettingsView
//
// Lets the user choose which page opens in the Home tab: the default Home feed,
// Library, or a specific playlist from their YouTube account. Pushed via
// NavigationLink rather than a Form Picker so it works reliably on tvOS 27.

struct HomePageSettingsView: View {
    @Environment(SettingsStore.self) private var store
    @Environment(AuthService.self) private var auth
    @Environment(\.innerTubeAPI) private var api
    @Environment(\.dismiss) private var dismiss

    @State private var playlists: [PlaylistInfo] = []
    @State private var loadedAccountIdentity: String?
    @State private var isLoadingPlaylists = false
    @State private var loadError: String?
    @State private var showSignIn = false
    @State private var reloadTrigger = 0

    #if os(tvOS)
    private enum FocusOption: Hashable {
        case `default`
        case library
        case playlist(String)
    }
    @FocusState private var focusedOption: FocusOption?

    private var currentFocusOption: FocusOption {
        switch store.settings.homePage {
        case .default: return .default
        case .library: return .library
        case .playlist(let id, _): return .playlist(id)
        }
    }
    #endif

    private var displayedPlaylists: [PlaylistInfo] {
        var result: [PlaylistInfo] = []
        var seen = Set<String>()
        if case .playlist(let id, let title) = store.settings.homePage,
            !playlists.contains(where: { $0.id == id })
        {
            let displayTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(PlaylistInfo(id: id, title: displayTitle.isEmpty ? id : displayTitle))
            seen.insert(id)
        }
        for playlist in playlists where seen.insert(playlist.id).inserted {
            result.append(playlist)
        }
        return result
    }

    var body: some View {
        List {
            pagesSection
            playlistsSection
        }
        .navigationTitle("Home Page")
        #if os(iOS)
        .toolbar(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if os(tvOS)
        .defaultFocus($focusedOption, currentFocusOption)
        #endif
        .sheet(isPresented: $showSignIn) { SignInView() }
        .task(
            id: LoadTaskID(
                accountIdentity: auth.accountIdentity,
                isSignedIn: auth.isSignedIn,
                reloadTrigger: reloadTrigger
            )
        ) {
            await loadPlaylists()
        }
    }

    private struct LoadTaskID: Equatable {
        let accountIdentity: String
        let isSignedIn: Bool
        let reloadTrigger: Int
    }

    // MARK: - Sections

    private var pagesSection: some View {
        Section("Pages") {
            pageRow(
                title: "Home",
                symbol: AppSymbol.home,
                isSelected: store.settings.homePage == .default,
                accessibilityID: "settings.homePage.default"
            ) {
                select(.default)
            }
            #if os(tvOS)
            .focused($focusedOption, equals: .default)
            #endif

            pageRow(
                title: "Library",
                symbol: AppSymbol.library,
                isSelected: store.settings.homePage == .library,
                accessibilityID: "settings.homePage.library"
            ) {
                select(.library)
            }
            #if os(tvOS)
            .focused($focusedOption, equals: .library)
            #endif
        }
    }

    private var playlistsSection: some View {
        Section {
            ForEach(displayedPlaylists) { playlist in
                playlistRow(playlist)
                    #if os(tvOS)
                .focused($focusedOption, equals: .playlist(playlist.id))
                    #endif
            }

            if !auth.isSignedIn {
                Button("Sign in with Google") { showSignIn = true }
                    .accessibilityIdentifier("settings.homePage.signInButton")
            } else if isLoadingPlaylists && playlists.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Loading playlists…")
                        .foregroundStyle(.secondary)
                }
            } else if let loadError {
                Text(loadError)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Retry") { reloadTrigger += 1 }
                    .accessibilityIdentifier("settings.homePage.retryButton")
            }
        } header: {
            Text("Playlists")
        } footer: {
            if !auth.isSignedIn {
                Text("Sign in to choose one of your playlists as your home page.")
            }
        }
    }

    // MARK: - Rows

    private func pageRow(
        title: LocalizedStringKey,
        symbol: String,
        isSelected: Bool,
        accessibilityID: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: symbol)
                    .foregroundStyle(.primary)
                Spacer()
                if isSelected {
                    checkmarkIcon
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier(accessibilityID)
    }

    private func playlistRow(_ playlist: PlaylistInfo) -> some View {
        Button {
            select(.playlist(id: playlist.id, title: playlist.title))
        } label: {
            HStack {
                Label {
                    Text(playlist.title)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } icon: {
                    Image(systemName: playlist.id == "WL" ? AppSymbol.watchLater : AppSymbol.playlist)
                }
                Spacer()
                if let count = playlist.videoCount {
                    Text("\(count)")
                        .foregroundStyle(.secondary)
                }
                if isSelected(playlist: playlist) {
                    checkmarkIcon
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("settings.homePage.playlist.\(playlist.id)")
    }

    @ViewBuilder
    private var checkmarkIcon: some View {
        #if os(tvOS)
        Image(systemName: AppSymbol.checkmark)
        #else
        Image(systemName: AppSymbol.checkmark)
            .foregroundStyle(Color.accentColor)
        #endif
    }

    // MARK: - Actions & Loading

    private func isSelected(playlist: PlaylistInfo) -> Bool {
        if case .playlist(let id, _) = store.settings.homePage {
            return id == playlist.id
        }
        return false
    }

    private func select(_ page: HomePage) {
        store.settings.homePage = page
        dismiss()
    }

    private func loadPlaylists() async {
        let identity = auth.accountIdentity
        if loadedAccountIdentity != identity {
            playlists = []
            loadedAccountIdentity = identity
        }
        guard auth.isSignedIn else {
            playlists = []
            loadError = nil
            isLoadingPlaylists = false
            return
        }
        isLoadingPlaylists = true
        loadError = nil
        do {
            let token = try await auth.validAccessToken()
            guard !Task.isCancelled, auth.accountIdentity == identity else { return }
            await api.setAuthToken(token)
            let fetched = try await api.fetchUserPlaylists()
            guard !Task.isCancelled, auth.accountIdentity == identity else { return }
            playlists = fetched
            isLoadingPlaylists = false
        } catch {
            guard !Task.isCancelled else { return }
            if !auth.isSignedIn {
                // Permanent refresh failure signed the user out; show sign-in button.
                playlists = []
                loadError = nil
            } else {
                guard auth.accountIdentity == identity else { return }
                playlists = []
                loadError = error.localizedDescription
            }
            isLoadingPlaylists = false
        }
    }
}
