import SwiftUI
import MediaCore
import UIKit
import SwiftData
import Library
import Sync
import Metadata
import Playback

@main
struct ReelApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var settings: AppSettings
    @StateObject private var library: LibraryStore
    @StateObject private var sync: SyncEngine
    @StateObject private var player: PlayerCoordinator
    @StateObject private var downloads: DownloadManager
    @StateObject private var groupArt: GroupArtStore
    @StateObject private var smart: SmartCollectionStore
    @StateObject private var nav = AppNavigation()
    @StateObject private var launch = LaunchSequence()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // A write to a pipe whose reader has gone raises SIGPIPE, which kills the process by default;
        // the AirPlay copy writes to one, and its reader closes first when the stream is cancelled.
        signal(SIGPIPE, SIG_IGN)
        LaunchTrace.watch()
        Diagnostics.startMainThreadWatch()
        Diagnostics.backgroundStartInProgress = { VLCPlaybackEngine.libraryIsStarting ? "VLC's library start" : nil }
        LaunchTrace.step("opening the library store")
        let container: ModelContainer
        do { container = try LibrarySchema.container() }
        catch {
            // A broken store on launch is worse than an empty one; start fresh and say so in Settings.
            container = try! LibrarySchema.container(inMemory: true)
        }
        let store = LibraryStore(container: container)
        LaunchTrace.step("settings")
        let settings = AppSettings()
        _settings = StateObject(wrappedValue: settings)
        _library = StateObject(wrappedValue: store)
        LaunchTrace.step("sync engine")
        let sync = SyncEngine(container: container, cloudContainerID: AppSettings.cloudContainerID)
        SyncEngine.documents = ShowMarkersSync()
        FrameGrabber.log = { Diagnostics.log("player", $0) }
        ShowMarkers.onChange = { [weak sync] in Task { @MainActor in sync?.pushPendingChanges() } }
        _sync = StateObject(wrappedValue: sync)
        LaunchTrace.step("player")
        _player = StateObject(wrappedValue: PlayerCoordinator(library: store))
        LaunchTrace.step("downloads, group art, collections")
        _downloads = StateObject(wrappedValue: DownloadManager(library: store))
        _groupArt = StateObject(wrappedValue: GroupArtStore(library: store))
        _smart = StateObject(wrappedValue: SmartCollectionStore(library: store))
        // Every local write pushes straight away, so putting one device down and picking up another just works.
        store.syncHooks = SyncHooks(changed: { [weak sync] in sync?.pushPendingChanges() },
                                    deleted: { [weak sync] keys in sync?.deleteRecords(named: keys) })
        sync.onChangesApplied = { [weak store] in store?.invalidateCaches(); store?.objectWillChange.send() }
        // Books found by a scan get their embedded tags (title, author, cover) read afterwards.
        store.scanFinished = { [weak store] _ in if let store { AudiobookTags.readPending(library: store); FileProbe.probePending(library: store) } }
        // Must happen before launch finishes, so here rather than in a view.
        LaunchTrace.step("background scans")
        BackgroundScans.register(library: store, settings: settings)
        #if canImport(VLCKit)
        VLCDirectorySource.register()   // SFTP and NFS sources, browsed and played through VLC
        #endif
        // VLC's library, the CloudKit engine and the marks migration follow in `LaunchSequence`,
        // after the first frame, behind the splash's status line.
        LaunchTrace.step("first body")
    }

    /// "Open in Reel" from another app (a file URL), or `reel://play?url=…` / `reel://x-callback-url/play?url=…`.
    /// Plays what a Siri intent asked for, once the scene is up.
    private func runPendingRoute() {
        guard let route = ReelRoutes.pending else { return }
        ReelRoutes.pending = nil
        switch route {
        case .continueWatching:
            if let (item, _) = library.continueWatching().first { player.play(item, settings: settings) }
        case .nextEpisode(let showKey):
            if let show = library.item(showKey), let next = library.nextEpisode(of: show) { player.play(next, settings: settings) }
        }
    }

    private func open(_ url: URL) {
        if url.isFileURL { player.playExternal(url, settings: settings); return }
        let scheme = url.scheme?.lowercased() ?? ""
        guard ["reel", "vlc-x-callback", "vlc", "vlcx"].contains(scheme) else { return }
        // Navigation and library links (reel://open/tv, reel://item?title=…); the stream form falls through.
        #if DEBUG
        // reel://debug-grab?file=Films/Aurora%20Over%20the%20Fjord%20(2021).mp4&from=30 — exercises the one-open
        // frame grab and the precise thumbnail on a bundled sample, logging what came back.
        if scheme == "reel", url.host == "debug-grab" { DebugGrab.run(url); return }
        if scheme == "reel", url.host == "debug-grab-current" { DebugGrab.runCurrent(url, player: player, library: library); return }
        if scheme == "reel", url.host == "debug-list" { DebugList.run(url, library: library); return }
        // reel://debug-stall?seconds=6 — blocks the main thread, to see the watch's samples in the log.
        if scheme == "reel", url.host == "debug-plain-root" {
            let level = Int(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "level" })?.value ?? "") ?? 1
            UserDefaults.standard.set(level, forKey: RootView.plainRootKey); Diagnostics.log("app", "root test level \(level) armed for the next launch"); return
        }
        if scheme == "reel", url.host == "debug-stall" { let secs = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "seconds" })?.value.flatMap(Double.init) ?? 6; Thread.sleep(forTimeInterval: secs); return }
        #if DEBUG
        if scheme == "reel", url.host == "debug-scan" { library.scanAll(providers: settings.providers); return }
        #endif
        #endif
        if scheme == "reel", DeepLinks.handle(url, nav: nav, library: library, player: player, settings: settings) { return }
        if scheme != "reel", !settings.acceptVLCLinks {
            Diagnostics.log("app", "ignored \(scheme) link: VLC links are off in Settings → Library")
            library.lastError = "A \(scheme):// link was ignored. Turn on “Accept VLC links” in Settings → Library to let other apps hand streams to Reel this way."
            return
        }
        // The plain VLC form embeds the stream after the scheme: vlc://http://host/path or vlc://smb://…
        if scheme == "vlc" || scheme == "vlcx", url.host != "x-callback-url" {
            let raw = String(url.absoluteString.dropFirst(scheme.count + 3))
            if let target = URL(string: raw) ?? URL(string: raw.removingPercentEncoding ?? raw), target.scheme != nil {
                Diagnostics.log("app", "opened via \(scheme): \(Diagnostics.safe(target))")
                player.playExternal(target, settings: settings)
                return
            }
        }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let action = (url.host == "x-callback-url" ? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) : url.host) ?? ""
        // reel://play?url=…  reel://x-callback-url/play?url=…  vlc-x-callback://x-callback-url/stream?url=… (and /download)
        guard ["play", "stream", "download"].contains(action),
              let raw = comps?.queryItems?.first(where: { $0.name == "url" })?.value, let target = URL(string: raw) else { return }
        let title = comps?.queryItems?.first(where: { $0.name == "title" || $0.name == "filename" })?.value
        Diagnostics.log("app", "opened via \(scheme) \(action): \(Diagnostics.safe(target))")
        player.playExternal(target, title: title, settings: settings)
    }

    /// Incremental scan of every source when the app comes to the foreground: listing is cheap and only
    /// new or changed files go to TMDb. Throttled so switching apps doesn't restart it every time.
    /// Persisted, so killing and relaunching the app inside ten minutes does not scan again: each scan
    /// publishes progress every second, which has every screen rebuilding its rows for its duration.
    private var lastForegroundScan: Date {
        get { UserDefaults.standard.object(forKey: "reel.lastForegroundScan") as? Date ?? .distantPast }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: "reel.lastForegroundScan") }
    }

    @State private var hasActivated = false
    @State private var restoreAssertion: UIBackgroundTaskIdentifier = .invalid
    private func endRestoreAssertion() {
        guard restoreAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(restoreAssertion)
        restoreAssertion = .invalid
    }

    private func scanForNewMediaIfDue() {
        guard settings.scanOnLaunch, settings.hasCompletedOnboarding, !library.isScanning,
              Date().timeIntervalSince(lastForegroundScan) > 10 * 60, !library.sources().isEmpty else { return }
        Diagnostics.log("app", "scan on launch starting")
        lastForegroundScan = Date()
        library.scanAll(providers: settings.providers)
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                RootView()
                if !launch.ready { LaunchView(launch: launch).transition(.opacity) }
            }
                .task { await launch.run(player: player, sync: sync) }
                .environmentObject(settings)
                .environmentObject(library)
                .environmentObject(sync)
                .environmentObject(player)
                .environmentObject(downloads)
                .environmentObject(groupArt)
                .environmentObject(smart)
                .environmentObject(nav)
                .modelContainer(library.container)
                .background(WindowAppearance(scheme: settings.theme.colorScheme).frame(width: 0, height: 0))
                .task {
                    _ = ExternalDisplay.shared   // start watching for a mirrored TV
                    player.watchExternalDisplay(settings: settings)
                    library.purgePendingDeletions()
                    // Launch work that nobody is waiting for runs after Home has drawn its first rows.
                    try? await Task.sleep(for: .seconds(2))
                    await ImageLoader.shared.enforceLimit()
                    HLSRemuxer.sweep()
                    // TMDB's terms: nothing cached beyond six months.
                    let purged = await MetadataCache().purgeExpired()
                    if purged > 0 { Diagnostics.log("library", "metadata cache: \(purged) entries older than six months removed") }
                }
                .task {
                    // Siri: act on a route an intent left, and keep the show list Siri's picker reads current.
                    ReelRoutes.onPending = { runPendingRoute() }
                    runPendingRoute()
                    ReelRoutes.writeShowsSnapshot(library.items(kind: .show).map { ($0.itemKey, $0.title) })
                }
                .onReceive(library.objectWillChange.debounce(for: .seconds(5), scheduler: DispatchQueue.main)) { _ in
                    ReelRoutes.writeShowsSnapshot(library.items(kind: .show).map { ($0.itemKey, $0.title) })
                }
                .task(priority: .background) {
                    try? await Task.sleep(for: .seconds(4))
                    if let tmdb = settings.tmdb { await library.backfillCollections(tmdb: tmdb) }
                }
                .onOpenURL { url in open(url) }
                #if DEBUG
                // Automation without the "Open in Reel?" prompt: a reel:// link written to
                // Documents/command.txt is opened and the file removed. Debug builds only.
                .task {
                    let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("command.txt")
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                        try? FileManager.default.removeItem(at: file)
                        if let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) { open(url) }
                    }
                }
                #endif
                .onReceive(NotificationCenter.default.publisher(for: AppDelegate.remoteNotification)) { _ in
                    Task { await sync.fetchNow() }
                }
                .onChange(of: scenePhase) { _, phase in
                    Diagnostics.log("app", "scene \(phase)")
                    // Leaving the foreground (switching apps, locking, PiP hand-off): save the position
                    // now and get it to iCloud before iOS suspends us, so the other device can pick up
                    // exactly where this one stopped.
                    if phase == .inactive || phase == .background {
                        player.flushProgress()
                        let assertion = UIApplication.shared.beginBackgroundTask(withName: "Reel progress sync")
                        Task { await sync.sendNow(); UIApplication.shared.endBackgroundTask(assertion) }
                    }
                    // A restore in progress keeps running for as long as iOS allows after the app is
                    // minimised (typically half a minute), and picks up where it left off on return.
                    if phase == .background, sync.restore != nil, restoreAssertion == .invalid {
                        restoreAssertion = UIApplication.shared.beginBackgroundTask(withName: "Reel restore") { endRestoreAssertion() }
                    }
                    if phase == .active { endRestoreAssertion() }
                    if phase == .active {
                        // The first activation is launch: give the first frame a second before the fetch.
                        let delay: Duration = hasActivated ? .zero : .seconds(1.5)
                        hasActivated = true
                        Task { try? await Task.sleep(for: delay); await sync.fetchNow(); sync.pushPendingChanges() }
                        // Books whose tags were not read (the app was put away mid-scan) get them now.
                        Task { try? await Task.sleep(for: .seconds(8)); Diagnostics.timeMain("post-launch book tidy and probe") { library.tidyBookTitles(); library.dedupeFolderRules(); library.redoBookLookupsOnce(key: "bookLookupRedo3"); AudiobookTags.readPending(library: library); FileProbe.probePending(library: library) } }
                        // A scan publishes progress every second and every screen rebuilds on it; on a
                        // cold launch Home gets several seconds to itself first.
                        Task { try? await Task.sleep(for: delay == .zero ? .zero : .seconds(6)); scanForNewMediaIfDue() }
                    }
                    guard phase == .background else { return }
                    // Finish an interrupted scan or match soon; otherwise refresh daily (PLAN §11.3).
                    let pending = library.isScanning || library.unmatchedFileCount() > 0
                    BackgroundScans.schedule(after: pending ? 60 : 24 * 3600)
                }
        }
    }
}
