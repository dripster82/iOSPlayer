import SwiftUI
import MediaCore
import Library
import Sync

struct HomeView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var player: PlayerCoordinator
    @EnvironmentObject private var sync: SyncEngine
    @State private var fixMatchTarget: MediaItem?
    @State private var showReview = false
    /// Rows are computed off the render path: the store publishes on every scan step, and walking every
    /// show for Next Up on each of those re-renders was dropping taps in the player sitting above Home.
    @State private var rows = Rows()
    @State private var refreshTask: Task<Void, Never>?

    struct Rows {
        var continueWatching: [(MediaItem, WatchState)] = []
        var nextUp: [MediaItem] = []
        var favourites: [MediaItem] = []
        var recentlyAdded: [MediaItem] = []
        var isEmpty = false
        var reviewCount = 0
        var unmatched = 0
        var offlineSource: SourceRecord?
        /// False until the first pass has run, so the empty-library screen never flashes on launch.
        var loaded = false
    }

    var body: some View {
        let _ = Diagnostics.count("Home body")
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                TraitProbe(name: "home scroll content").frame(width: 0, height: 0)
                offlineBanner
                scanBanner
                unmatchedBanner
                syncStatus
                ItemRow(title: "Continue Watching", items: rows.continueWatching.map(\.0), wide: true, subtitle: { item in
                    guard let ws = rows.continueWatching.first(where: { $0.0.itemKey == item.itemKey })?.1 else { return "" }
                    let left = MediaFormat.minutesLeft(ws.duration - ws.position)
                    if item.isAudiobookPart { return "Part \(item.episodeNumber ?? 0) · \(left)" }
                    // An episode shows its code and name as in Next Up (the card's title is the show),
                    // with the time left on a second line so a long name does not push it off.
                    guard item.kind == .episode else { return left }
                    return [item.episodeCode, item.title].compactMap { $0 }.joined(separator: " · ") + "\n" + left
                }, onTap: { player.play($0, settings: settings) }, isContinueWatching: true, subtitleLines: 2, fixMatchTarget: $fixMatchTarget)
                ItemRow(title: "Next Up", items: rows.nextUp, wide: true, subtitle: { [$0.episodeCode, $0.title].compactMap { $0 }.joined(separator: " · ") }, onTap: { player.play($0, settings: settings) }, fixMatchTarget: $fixMatchTarget)
                ItemRow(title: "Favourites", items: rows.favourites, fixMatchTarget: $fixMatchTarget)
                ItemRow(title: "Recently Added", items: rows.recentlyAdded, subtitle: { _ in "Added recently" }, fixMatchTarget: $fixMatchTarget)
                if !rows.loaded {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 80)
                } else if rows.isEmpty {
                    ContentUnavailableView {
                        Label("Your library is empty", systemImage: "film.stack")
                    } description: {
                        Text(settings.tmdb == nil ? "Add a TMDb API key in Settings, then add a source and scan."
                             : rows.unmatched > 0 ? "Your files are scanned but not matched yet. Tap Match now above."
                             : "Add a source and run a scan to fill it.")
                    } actions: {
                        NavigationLink("Open Sources") { SourcesView() }
                    }.padding(.top, 60)
                }
            }
            .padding(.vertical)
        }
        // Pull to refresh: push anything pending, fetch the other devices' progress, favourites and
        // fixes, then rebuild the rows from the result.
        .refreshable {
            await sync.syncNow()
            refreshRows()
        }
        .navigationTitle("Home")
        .searchButton(history: true)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                let n = rows.reviewCount
                NavigationLink(value: LibraryRoute.needsReview) {
                    Image(systemName: "wrench.and.screwdriver").overlay(alignment: .topTrailing) {
                        if n > 0 { Text("\(n)").font(.caption2.bold()).padding(3).background(.red, in: Circle()).foregroundStyle(.white).offset(x: 8, y: -8) }
                    }
                }
                NavigationLink(value: LibraryRoute.collections) { Image(systemName: "rectangle.stack") }
                NavigationLink(value: LibraryRoute.settings) { Image(systemName: "gearshape") }
            }
        }
        .itemNavigation()
        .sheet(item: $fixMatchTarget) { FixMatchView(item: $0) }
        .background(TraitProbe(name: "home").frame(width: 0, height: 0))
        .task { await refreshRowsInChunks() }
        .onReceive(library.objectWillChange) { _ in Diagnostics.count("library change"); scheduleRefresh() }
    }

    /// The first pass, after the first frame: cheap rows first, so Continue Watching is up within a
    /// frame or two, then a breath between the heavier queries so the screen stays responsive.
    private func refreshRowsInChunks() async {
        guard !rows.loaded else { return }
        var r = Rows()
        Diagnostics.timeMain("Home rows, first chunk (continue watching, recently added)") {
            r.continueWatching = library.continueWatching()
            r.recentlyAdded = library.recentlyAdded()
            r.offlineSource = library.sources().first(where: { $0.status == .offline || $0.status == .authFailed })
        }
        r.loaded = true
        rows = r
        await Task.yield()
        Diagnostics.timeMain("Home rows, second chunk (next up, favourites)") {
            r.nextUp = library.nextUp()
            r.favourites = Array(library.favourites().prefix(12))
        }
        rows = r
        await Task.yield()
        Diagnostics.timeMain("Home rows, third chunk (counts)") {
            r.isEmpty = r.recentlyAdded.isEmpty && library.items(kind: .film).isEmpty && library.items(kind: .show).isEmpty && library.audiobooks().isEmpty
            r.reviewCount = library.reviewCount()
            r.unmatched = library.unmatchedFileCount()
        }
        rows = r
    }

    /// Coalesces bursts of store changes (a running scan) into one recompute, after the change has landed.
    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            refreshRows()
        }
    }

    private func refreshRows() {
      Diagnostics.timeMain("Home rows refresh after a store change") {
        var r = Rows()
        r.loaded = true
        r.continueWatching = library.continueWatching()
        r.nextUp = library.nextUp()
        r.favourites = Array(library.favourites().prefix(12))
        r.recentlyAdded = library.recentlyAdded()
        r.isEmpty = r.recentlyAdded.isEmpty && library.items(kind: .film).isEmpty && library.items(kind: .show).isEmpty && library.audiobooks().isEmpty
        r.reviewCount = library.reviewCount()
        r.unmatched = library.unmatchedFileCount()
        r.offlineSource = library.sources().first(where: { $0.status == .offline || $0.status == .authFailed })
        rows = r
      }
    }

    @ViewBuilder private var offlineBanner: some View {
        if let s = rows.offlineSource {
            Banner(colour: .red, text: s.status == .authFailed ? "Password rejected for \(s.name)." : "\(s.name) is offline. Showing cached library.") {
                NavigationLink("Details") { SourceDetailView(source: s) }
            }
        }
    }
    /// One line on how the other device's progress is getting here. A problem names its cause (the
    /// CloudKit code, not "Failed to send changes") and links to Settings, where Sync now retries it.
    @ViewBuilder private var syncStatus: some View {
        if sync.isEnabled {
            if let r = sync.restore {
                let pct = r.fraction.map { " · \(Int($0 * 100))%" } ?? ""
                Banner(colour: .blue, text: "Restoring from iCloud: \(r.items.formatted()) titles, \(r.files.formatted()) files\(pct)") {
                    Button("Show") { sync.showRestore() }
                }
            } else if let e = sync.lastError {
                Banner(colour: .orange, text: "Sync problem: \(e)") { NavigationLink("Details") { SettingsView() } }
            } else if let at = sync.lastSyncedAt {
                Label(sync.isSyncing ? "Syncing…" : "Synced \(at.formatted(.relative(presentation: .named)))", systemImage: sync.isSyncing ? "arrow.triangle.2.circlepath.icloud" : "checkmark.icloud")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
            }
        }
    }
    @ViewBuilder private var scanBanner: some View {
        if let p = library.scanProgress.values.first(where: { $0.phase != .done && $0.phase != .failed }) {
            Banner(colour: .yellow, text: "\(p.sourceName): \(SourcesView.progressText(p).lowercased())\(p.phase == .matching && p.matched > 0 ? " · \(p.matched) matched" : "")") {
                if p.phase == .matching, p.matchTotal > 0 { ProgressView(value: Double(p.matchDone), total: Double(p.matchTotal)).frame(width: 60) } else { ProgressView() }
            }
        }
    }
    /// Files were scanned but never matched (no TMDb key at the time, or the matcher hit errors).
    @ViewBuilder private var unmatchedBanner: some View {
        let scanning = library.scanProgress.values.contains { $0.phase != .done && $0.phase != .failed }
        let unmatched = rows.unmatched
        if !scanning, unmatched > 0 {
            if let err = library.lastMatchError {
                Banner(colour: .red, text: "\(unmatched) files not matched. Last error: \(err)") {
                    Button("Retry") { library.scanAll(providers: settings.providers) }.disabled(settings.tmdb == nil)
                }
            } else {
                Banner(colour: .yellow, text: settings.tmdb == nil ? "\(unmatched) files scanned. Add a TMDb key in Settings to match them." : "\(unmatched) files scanned but not matched yet.") {
                    if settings.tmdb != nil { Button("Match now") { library.scanAll(providers: settings.providers) } }
                    else { NavigationLink("Settings") { SettingsView() } }
                }
            }
        }
    }
}

struct Banner<Trailing: View>: View {
    let colour: Color
    let text: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack {
            Text(text).font(.footnote)
            Spacer()
            trailing.font(.footnote.weight(.semibold))
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 2).fill(colour).frame(width: 3).padding(.vertical, 8) }
        .padding(.horizontal)
    }
}
