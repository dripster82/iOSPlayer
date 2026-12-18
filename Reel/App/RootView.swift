import SwiftUI
import Sync
import Library
import MediaCore

enum AppSection: String, CaseIterable, Identifiable {
    case home, tv, films, audiobooks, downloads, files, favourites, history, collections, sources, search, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: "Home"; case .tv: "TV Shows"; case .films: "Films"; case .audiobooks: "Audiobooks"; case .downloads: "Downloads"; case .files: "Files"; case .favourites: "Favourites"; case .history: "History"
        case .collections: "Collections"; case .sources: "Sources"; case .search: "Search"; case .settings: "Settings"
        }
    }
    var icon: String {
        switch self {
        case .home: "house"; case .tv: "tv"; case .films: "film"; case .audiobooks: "headphones"; case .downloads: "arrow.down.circle"; case .files: "folder"; case .favourites: "heart"; case .history: "clock"
        case .collections: "rectangle.stack"; case .sources: "externaldrive.connected.to.line.below"; case .search: "magnifyingglass"; case .settings: "gearshape"
        }
    }
    /// The sidebar's sections above Settings; Audiobooks only once a scan has found a book.
    static func sidebarSections(hasBooks: Bool) -> [AppSection] {
        [.home, .tv, .films] + (hasBooks ? [.audiobooks] : []) + [.downloads, .files, .favourites, .history, .collections, .sources, .search]
    }

    @ViewBuilder var view: some View {
        switch self {
        case .home: HomeView()
        case .tv: TVView()
        case .films: FilmsView()
        case .audiobooks: AudiobooksView()
        case .downloads: DownloadsView()
        case .files: FilesView()
        case .favourites: FavouritesView()
        case .history: HistoryView()
        case .collections: CollectionsView()
        case .sources: SourcesView()
        case .search: SearchView()
        case .settings: SettingsView()
        }
    }
}

/// iPhone: tab bar. iPad: sidebar + split view. The player is a full-screen cover over both.
struct RootView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var player: PlayerCoordinator
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var nav: AppNavigation
    @EnvironmentObject private var sync: SyncEngine

    /// One launch with a cut-down tree, to bisect the post-reboot freeze (set by
    /// `reel://debug-plain-root?level=N`, cleared on use). 1: a plain label (cleared the shell and
    /// iPadOS on 16 Nov: no freeze). 2: the split view with the sidebar and an empty detail.
    /// 3: a navigation stack holding Home, no split view. 4: the split view with a plain detail stack.
    @State private var testLevel = UserDefaults.standard.integer(forKey: RootView.plainRootKey)
    static let plainRootKey = "reel.debugPlainRootLevel"

    @ViewBuilder private var sidebar: some View {
        List(selection: $nav.section) {
            ForEach([AppSection.home, .tv, .films, .downloads, .files, .favourites, .history, .collections, .sources, .search]) { s in
                Label(s.title, systemImage: s.icon).tag(s)
            }
        }
        .navigationTitle("Reel")
    }

    var body: some View {
        let _ = Diagnostics.count("Root body")
        Group {
            if testLevel > 0 {
                Group {
                    switch testLevel {
                    case 2: NavigationSplitView { sidebar } detail: { Text("Detail") }
                    case 3: NavigationStack { HomeView() }
                    case 4: NavigationSplitView { sidebar } detail: { NavigationStack { Text("Detail") } }
                    default: Text("Plain root test").font(.largeTitle)
                    }
                }
                .task { UserDefaults.standard.removeObject(forKey: RootView.plainRootKey); Diagnostics.log("app", "root test level \(testLevel) launch (flag cleared)") }
            } else if !settings.hasCompletedOnboarding && library.sources().isEmpty {
                OnboardingView()
            } else if let progress = sync.restore, !sync.restoreHidden {
                RestoreView(progress: progress)
            } else if sizeClass == .regular, !settings.iPadSystemSidebar {
                ReelSidebarLayout()
            } else if sizeClass == .regular {
                NavigationSplitView {
                    // Audiobooks shows only once a scan has found a book.
                    let hasBooks = !library.audiobooks().isEmpty
                    List(selection: $nav.section) {
                        ForEach(AppSection.sidebarSections(hasBooks: hasBooks)) { s in
                            Label(s.title, systemImage: s.icon).tag(s)
                        }
                        Spacer()
                        Label(AppSection.settings.title, systemImage: AppSection.settings.icon).tag(AppSection.settings)
                    }
                    .navigationTitle("Reel")
                } detail: {
                    NavigationStack(path: nav.binding(for: nav.section ?? .home)) { (nav.section ?? .home).view }
                }
            } else {
                // Five tabs fit the phone's bar without a "More" tab: Home, TV, Films, Audiobooks once
                // a book exists, and Files (Downloads is its first row). Search is the magnifier in
                // every tab's top bar; Sources sits in Settings → Libraries.
                let hasBooks = !library.audiobooks().isEmpty
                TabView(selection: Binding(get: { nav.section ?? .home }, set: { nav.section = $0 })) {
                    ForEach([AppSection.home, .tv, .films] + (hasBooks ? [.audiobooks] : []) + [.files]) { s in
                        NavigationStack(path: nav.binding(for: s)) { s.view }
                            .tabItem { Label(s.title, systemImage: s.icon) }
                            .tag(s)
                    }
                }
                // The last book removed while its tab is up: the tab goes, so the selection must too.
                .onChange(of: hasBooks) { _, has in if !has, nav.section == .audiobooks { nav.section = .home } }
            }
        }
        .onAppear { LaunchTrace.firstFrame(state: UIApplication.shared.applicationState); nav.searchIsAPage = sizeClass == .compact }
        // The one long-press recogniser for every poster shelf (see LongPressRelay).
        .background(LongPressRelayInstaller().frame(width: 0, height: 0))
        .background(TraitProbe(name: "root").frame(width: 0, height: 0))
        // The root's size at the first frame and on every change: a lazy shelf laid out at an unbounded
        // or placeholder width would build every card, and the post-reboot stall looks like that.
        .background(GeometryReader { g in
            Color.clear.onChange(of: g.size, initial: true) { _, size in
                Diagnostics.log("app", "root size \(Int(size.width))×\(Int(size.height)), size class \(sizeClass == .compact ? "compact" : sizeClass == .regular ? "regular" : "none")")
            }
        })
        .onChange(of: sizeClass) { _, c in nav.searchIsAPage = c == .compact }
        .fullScreenCover(isPresented: $player.isPresented) {
            PlayerView()
        }
        .alert("Couldn't play", isPresented: Binding(get: { player.loadError != nil && !player.isPresented }, set: { if !$0 { player.loadError = nil } })) {
            Button("OK") { player.loadError = nil }
        } message: { Text(player.loadError ?? "") }
    }
}


/// iPad: Reel's own sidebar beside one navigation stack, instead of `NavigationSplitView`. On trial
/// from 18 Dec 2026: about 40 % of cold launches froze for 15–34 s inside one render pass in which
/// the split view kept re-setting its columns' hosting controllers and UIKit kept re-walking the
/// tree's traits (HANDOVER, "the freeze is not about restarts"). This layout has one hosting view
/// for the whole screen and no split view controller. Settings → System sidebar brings the split
/// view back.
struct ReelSidebarLayout: View {
    @EnvironmentObject private var nav: AppNavigation
    @EnvironmentObject private var library: LibraryStore
    @SceneStorage("reel.sidebarShown") private var sidebarShown = true

    private let sidebarWidth: CGFloat = 280

    var body: some View {
        HStack(spacing: 0) {
            if sidebarShown {
                sidebar.frame(width: sidebarWidth)
                    .transition(.move(edge: .leading))
                Divider().ignoresSafeArea()
            }
            NavigationStack(path: nav.binding(for: nav.section ?? .home)) {
                (nav.section ?? .home).view
                    // Beside the sidebar a large title lost its leading margin and touched it, so it
                    // is inline-large there; with the sidebar hidden the usual large title leaves the
                    // bar's leading side free for the sidebar button (inline-large put it in "…").
                    .toolbarTitleDisplayMode(sidebarShown ? .inlineLarge : .automatic)
                    .toolbar {
                        // While the sidebar is up its button sits in the sidebar, as in the system one.
                        if !sidebarShown {
                            ToolbarItem(placement: .topBarLeading) { toggleButton }
                        }
                    }
            }
        }
    }

    private var toggleButton: some View {
        Button { withAnimation(.snappy) { sidebarShown.toggle() } } label: { Image(systemName: "sidebar.left") }
            .accessibilityLabel(sidebarShown ? "Hide sidebar" : "Show sidebar")
    }

    private var sidebar: some View {
        let hasBooks = !library.audiobooks().isEmpty
        return ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Reel").font(.title2.bold())
                    Spacer()
                    toggleButton.font(.title3).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 10)
                ForEach(AppSection.sidebarSections(hasBooks: hasBooks)) { row($0) }
                Spacer(minLength: 28)
                row(.settings)
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color(.secondarySystemBackground).ignoresSafeArea())
    }

    /// A sidebar row in the system style: a grey capsule and accent-coloured label when selected.
    private func row(_ s: AppSection) -> some View {
        let selected = (nav.section ?? .home) == s
        return Button { nav.section = s } label: {
            Label(s.title, systemImage: s.icon)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 11).padding(.horizontal, 14)
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                .background(selected ? Color.primary.opacity(0.09) : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
