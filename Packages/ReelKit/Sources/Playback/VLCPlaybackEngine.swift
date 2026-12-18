#if canImport(VLCKit)
import Foundation
import Combine
import MediaCore
import MediaSources
import VLCKit
#if canImport(UIKit)
import UIKit
import AVFoundation
#endif

/// VLCKit 4 wrapper. Owns one `VLCMediaPlayer` and republishes its state for SwiftUI.
/// The video is rendered into whatever view is assigned to `drawable` (see `VLCVideoView`), which
/// also hands the engine VLCKit's Picture in Picture controller once the video output is up.
@MainActor
public final class VLCPlaybackEngine: NSObject, PlaybackEngine, VLCMediaPlayerDelegate {

    @Published public private(set) var status: PlaybackStatus = .idle
    private func setStatus(_ new: PlaybackStatus) {
        guard new != status else { return }
        status = new
        log("status \(new) at \(Int(clock.time))s")
        if new == .paused { pausedAt = Date() }
        #if canImport(UIKit)
        pip.update(playing: Self.countsAsPlaying(new), time: clock.time, duration: clock.duration)
        if new == .playing { attachDisplayLayerIfNeeded() }
        #endif
    }
    /// Position and length. Observe `clock` in views that must redraw every tick; read `time` /
    /// `duration` everywhere else.
    public let clock = PlaybackClock()
    /// What the stream turned out to contain, reported once the tracks are known: video codec name,
    /// an audio summary ("DTS 5.1 · AAC 2.0"), a subtitle summary, and the duration in seconds.
    public struct Probe: Sendable, Equatable { public var videoCodec: String?; public var audio: String?; public var subtitles: String?; public var duration: TimeInterval }
    public var onProbe: ((String, Probe) -> Void)?
    /// What is playing, for a second player that wants the same stream (the scrub preview).
    public var currentURL: URL? { item?.url }
    public var currentOptions: PlaybackOptions { options }
    /// Every seek the viewer asked for (scrubber, double-tap, skip buttons), as (from, to). Internal
    /// seeks (resume, reconnect) do not report. Used to learn where a show's titles end.
    public var onUserSeek: ((TimeInterval, TimeInterval) -> Void)?

    /// The last 40 things this engine logged, for the failure report.
    private var events: [String] = []
    private static let stamp: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
    private func log(_ message: String) {
        Diagnostics.log("player", message)
        events.append("\(Self.stamp.string(from: Date())) \(message)")
        if events.count > 40 { events.removeFirst(events.count - 40) }
    }

    /// Everything known about this playback session, for "Copy details" on the error card: what was
    /// playing, where it got to, how often it reconnected, VLC's counters, the tracks, and the log.
    public func sessionReport() -> String {
        var lines = ["status: \(status)", "position: \(Int(clock.time))s of \(Int(clock.duration))s, rate \(rate)"]
        if let item { lines.append("url: \(Diagnostics.safe(item.url))"); lines.append("start at: \(Int(item.startAt))s, external subtitles: \(item.externalSubtitles.count)") }
        lines.append("reconnects: \(recoveries), open timeouts: \(openTimeouts), player rebuilt: \(rebuilds)")
        lines.append("options: hw=\(options.hardwareDecoding) cache=\(options.networkCachingMS)ms boost=\(options.dialogueBoost) audio=\(options.preferredAudioLanguage ?? "-") subs=\(options.subtitlesOnByDefault ? options.preferredSubtitleLanguage ?? "on" : "off")")
        if let s = playerIfMade?.media?.statistics {
            lines.append("video: decoded \(s.decodedVideo), shown \(s.displayedPictures), lost \(s.lostPictures)")
            lines.append("audio: decoded \(s.decodedAudio), played \(s.playedAudioBuffers), lost \(s.lostAudioBuffers)")
            lines.append("demux: read \(s.demuxReadBytes / 1_000_000) MB, corrupted \(s.demuxCorrupted), discontinuities \(s.demuxDiscontinuity), input \(Int(s.inputBitrate * 8000)) kbit/s")
        }
        lines.append("video tracks: " + ((playerIfMade?.videoTracks ?? []).map(\.trackName).joined(separator: ", ").nilIfEmpty ?? "none"))
        lines.append("audio tracks: " + (audioTracks.map { "\($0.name)\($0.id == currentAudioTrack ? " ✓" : "")" }.joined(separator: ", ").nilIfEmpty ?? "none"))
        lines.append("subtitle tracks: " + (subtitleTracks.map { "\($0.name)\($0.id == currentSubtitleTrack ? " ✓" : "")" }.joined(separator: ", ").nilIfEmpty ?? "none"))
        lines.append("chapters: \(chapters.count), picture in picture: \(isPictureInPictureActive)")
        lines.append("thermal: \(ProcessInfo.processInfo.thermalState.rawValue), low power: \(ProcessInfo.processInfo.isLowPowerModeEnabled)")
        lines.append("")
        lines.append("events:")
        lines.append(contentsOf: events)
        return lines.joined(separator: "\n")
    }
    private var rebuilds = 0
    private var probed = false
    public var time: TimeInterval { clock.time }
    public var duration: TimeInterval { clock.duration }
    @Published public private(set) var rate: Float = 1
    @Published public private(set) var audioTracks: [MediaTrack] = []
    /// True once the stream has audio and no video at all (an audiobook, a song): the player shows a
    /// title card in place of the picture.
    @Published public private(set) var isAudioOnly = false
    @Published public private(set) var subtitleTracks: [MediaTrack] = []
    @Published public private(set) var currentAudioTrack: Int?
    @Published public private(set) var currentSubtitleTrack: Int?
    @Published public private(set) var chapters: [Chapter] = []
    @Published public private(set) var subtitleDelay: TimeInterval = 0
    @Published public private(set) var audioDelay: TimeInterval = 0

    /// True until playback has actually reached the requested resume point (within 5 s). While true,
    /// nothing should save progress: a save at 0:11 would overwrite the real position with the start.
    public var resumePending: Bool {
        guard let item, item.startAt > 0 else { return false }
        return !resumeConfirmed
    }
    /// Where playback is, or is about to be: the resume point until VLC has actually reached it.
    /// The clock reads zero for the first moments after a load, which is not a position to hand on.
    public var effectiveTime: TimeInterval { resumePending ? max(time, item?.startAt ?? 0) : time }
    private var resumeConfirmed = false
    private var resumeAttempts = 0
    private var lastResumeAttempt = Date.distantPast

    /// True once Reel's PiP controller has VLC's display layer for the current media.
    @Published public private(set) var canStartPictureInPicture = false
    /// True while the system PiP window is showing the video.
    @Published public private(set) var isPictureInPictureActive = false
    #if canImport(UIKit)
    /// Reel's own PiP window, kept for the life of the engine so the next episode follows into it.
    private let pip = ReelPictureInPicture()
    /// What the PiP window is told: buffering and opening are playing. A seek (the window's skip)
    /// goes through buffering for a moment, and reporting that as paused made AVKit "pause" to
    /// match, so every skip from the window stopped the video.
    private static func countsAsPlaying(_ s: PlaybackStatus) -> Bool { s == .playing || s == .buffering || s == .opening }
    #endif

    /// Replaced by `rebuildPlayer` when libvlc wedges (an input that never finishes stopping leaves
    /// every later open hanging); everything that holds a reference reads it through here.
    /// Made on first use, not when the engine is: the first VLCMediaPlayer brings up the shared
    /// VLCLibrary, which loads every plugin from the bundle, seconds on a cold disk right after a
    /// boot. The app warms it up (`warmUp`) once its first frame is on screen, behind a status line.
    private var _player: VLCMediaPlayer?
    /// A drawable handed over before the player exists; applied when it is made.
    private var pendingDrawable: AnyObject?
    public var player: VLCMediaPlayer {
        if let p = _player { return p }
        if !Self.libraryIsReady {
            // Whoever this is will now block until VLC's library is up. Name them in the log.
            let callers = Thread.callStackSymbols.dropFirst(1).prefix(6).map { $0.split(separator: " ", maxSplits: 3).last.map(String.init) ?? $0 }
            log("VLC player made before the library is ready (this blocks): \(callers.joined(separator: " < "))")
        }
        let p = VLCMediaPlayer()
        p.delegate = self
        if let d = pendingDrawable { p.drawable = d; pendingDrawable = nil }
        _player = p
        return p
    }
    /// The player if it exists, or can be made without waiting for the library; nil otherwise.
    /// Everything a view can reach before the first load (the drawable, layout, Fit/Fill, stats)
    /// goes through this, so none of it waits on the main thread for VLC's library: the iPad's
    /// 21:16 reboot launch sat 32 s on `drawable` being set by the player screen.
    private var playerIfMade: VLCMediaPlayer? { (_player != nil || Self.libraryIsReady) ? player : nil }
    /// Creates the VLC player once the library is up, so the first play does not pay for it. Never
    /// blocks: the player is made only after `awaitLibrary` returns.
    public func warmUp() { Task { @MainActor in await Self.awaitLibrary(); _ = player } }

    // MARK: - The shared VLCLibrary, off the main thread
    //
    // The first VLCMediaPlayer brings up the shared VLCLibrary: its module bank, every plugin
    // loaded and probed. Half a second warm; 13.6 s on the iPad in the first minute after a reboot
    // (15 Nov 2026), during which a player made on the main thread sat waiting for it and the
    // screen froze on the splash. So the library is brought up on a user-initiated background
    // task, and nothing on the main thread touches a VLC object until `libraryIsReady`: `load`
    // waits for it (the viewer sees the opening spinner and "Preparing the player"), and `warmUp`
    // waits for it.
    nonisolated(unsafe) private static var libraryTask: Task<Void, Never>?
    nonisolated(unsafe) public private(set) static var libraryIsReady = false
    /// True while the library is starting: the main-thread watch names it in its report.
    nonisolated(unsafe) public private(set) static var libraryIsStarting = false
    /// Run once the library is up, on its thread (the app attaches VLC's debug log here).
    nonisolated(unsafe) public static var onLibraryReady: (@Sendable () -> Void)?
    private static let libraryLock = NSLock()

    /// Starts the library coming up, once; cheap to call again. Not called at launch any more: on
    /// the iPad, in the first minute after a reboot, the library took 20–33 s to start and the
    /// main thread was frozen for exactly that long on every run, whether or not anything on it
    /// touched VLC (15 Nov 2026, four runs). So the library starts on the first play, behind the
    /// opening spinner and "Preparing the player…", and Home owes VLC nothing.
    nonisolated public static func startWarmingLibrary() {
        libraryLock.lock(); defer { libraryLock.unlock() }
        guard libraryTask == nil else { return }
        libraryIsStarting = true
        libraryTask = Task.detached(priority: .userInitiated) {
            let began = Date()
            #if canImport(VLCKit)
            _ = VLCLibrary.shared()
            #endif
            libraryIsReady = true
            libraryIsStarting = false
            let took = Date().timeIntervalSince(began)
            if took > 0.5 { Diagnostics.log("player", "VLC's library took \(String(format: "%.1f", took))s to come up, off the main thread") }
            onLibraryReady?()
        }
    }
    /// Returns once the library is up, starting it if nobody has.
    nonisolated public static func awaitLibrary() async {
        startWarmingLibrary()
        let task = libraryLock.withLock { libraryTask }
        await task?.value
    }
    private var loadGeneration = 0
    private var openTimeouts = 0

    /// A fresh VLCMediaPlayer wired like the old one. libvlc stops asynchronously; an SMB input stuck in
    /// a read sometimes never finishes, and the player then serialises every later open behind it,
    /// so the only way out is a new player. The drawable and PiP bridge move across.
    private func rebuildPlayer(reason: String) {
        rebuilds += 1
        let old = player
        let drawable = old.drawable
        old.delegate = nil
        old.stop()
        // Releasing the old player deallocates it, and VLCMediaPlayer's dealloc joins the input thread.
        // A wedged input never ends, so that join blocked the main thread until iOS killed the app
        // (0x8BADF00D). The last reference is dropped on a background thread instead; if the input
        // never finishes, that thread stays parked and the player leaks, which is the lesser evil.
        Task.detached(priority: .background) { [old] in
            try? await Task.sleep(for: .seconds(2))
            _ = old
        }
        _player = VLCMediaPlayer()
        player.delegate = self
        player.drawable = drawable
        log("rebuilt VLC player: \(reason)")
    }

    /// When the PiP window last closed. VLC's PiP output can take the inline video output down with it
    /// (closing the window with its X tells the system the content "stopped"), which would otherwise read
    /// as the stream ending and leave a black player; see `recoverAfterPictureInPicture`.
    private var pipEndedAt: Date?
    private var pipEndedRecently: Bool { pipEndedAt.map { Date().timeIntervalSince($0) < 4 } ?? false }
    private var item: PlaybackItem?
    private var options = PlaybackOptions()
    private var tracksLoaded = false
    private var appliedStart = false
    /// Once the viewer picks a subtitle track (or Off) in the sheet, the default rule stops interfering.
    private var userChoseSubtitle = false
    private var stopRequested = false
    private var hasPlayed = false
    /// VLCKit 4 addresses tracks by string id; the UI keeps integer ids, so these are indexed by `MediaTrack.id`.
    private var vlcAudioTracks: [VLCMediaPlayer.Track] = []
    private var vlcSubtitleTracks: [VLCMediaPlayer.Track] = []

    public override init() {
        super.init()
        #if canImport(UIKit)
        pip.log = { [weak self] in self?.log($0) }
        // Play from the window goes through `play()` like every other play, for the audio session
        // and the fresh clock after an interrupted pause.
        pip.onSetPlaying = { [weak self] playing in
            guard let self else { return }
            self.log(playing ? "play from the PiP window" : "pause from the PiP window")
            if playing { self.play() } else { self.pause() }
        }
        pip.onSkip = { [weak self] seconds in self?.skip(by: seconds) }
        pip.onStateChange = { [weak self] started in
            guard let self else { return }
            self.isPictureInPictureActive = started
            if !started { self.pipEndedAt = Date(); self.recoverAfterPictureInPicture() }
        }
        #endif
        #if canImport(UIKit)
        interruptionWatcher = NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in self?.handleAudioInterruption(note) }
        #endif
    }

    #if canImport(UIKit)
    private var interruptionWatcher: AnyCancellable?
    private var resumeAfterInterruption = false
    /// A call, Siri, an alarm or another app's audio takes the audio session; iOS also reports one
    /// on return when it suspended the session while the app was away. VLC's audio output does not
    /// listen for these, so it would carry on "playing" into a session that is no longer ours and
    /// the sound would be gone. Pause for the interruption; when it ends and iOS says to resume,
    /// take the session back and play on.
    private func handleAudioInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            let suspended = (note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt).map { AVAudioSession.InterruptionReason(rawValue: $0) == .appWasSuspended } ?? false
            log("audio session interrupted\(suspended ? " (the app was suspended)" : "") while \(status)")
            if suspended { sessionLostWhileAway = true; return }
            // Eight minutes into a pause iOS takes the session (no other app involved). VLC's clock
            // then comes back from the pause without the pause: the master clock never resets as it
            // does after a plain pause, and every picture is "too late" by the pause's length and
            // dropped (an iPad log showed 323 dropped for 1 shown over 13 s after a 12-minute pause).
            // The next play seeks to where it is, which gives VLC a fresh clock context.
            if status != .playing { clockStaleAfterInterruption = true }
            resumeAfterInterruption = status == .playing
            if status == .playing { player.pause() }
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0)
            log("audio session interruption ended\(options.contains(.shouldResume) ? ", resuming" : "")")
            try? AVAudioSession.sharedInstance().setActive(true)
            if resumeAfterInterruption, options.contains(.shouldResume) { play() }
            resumeAfterInterruption = false
        @unknown default: break
        }
    }
    /// iOS took the audio session while the app was suspended; the output is checked once play resumes.
    private var sessionLostWhileAway = false
    /// iOS took the audio session during a pause; the next play re-seeks to reset VLC's clock.
    private var clockStaleAfterInterruption = false
    #endif
    /// When the current pause began. VLC's clock does not always come back from a long pause (a
    /// 2.6-minute pause in the foreground left every picture "too late" by 160 s and dropped, with
    /// the sound playing on), so a play after a pause this long seeks to where it is, which gives
    /// VLC a fresh clock context. Only a pause too short to matter is left alone: the seek costs a
    /// moment's picture, and nobody knows how long a pause has to be before the clock fails.
    private var pausedAt: Date?
    private static let longPause: TimeInterval = 5

    /// The UIView VLC paints into. Set by `VLCVideoView`.
    public var drawable: AnyObject? {
        get { playerIfMade?.drawable as AnyObject? ?? pendingDrawable }
        set { if let p = playerIfMade { p.drawable = newValue } else { pendingDrawable = newValue } }
    }

    // MARK: - PlaybackEngine

    public func load(_ item: PlaybackItem, options: PlaybackOptions) {
        recoveries = 0
        reconnectTimer?.cancel(); reconnectTimer = nil
        reconnecting = nil
        openTimeouts = 0
        loadGeneration += 1
        guard Self.libraryIsReady else {
            // The first play right after a launch: VLC's library is still coming up on its thread.
            // Wait for it here rather than block the main thread in the player's init.
            let generation = loadGeneration
            let began = Date()
            setStatus(.opening)
            log("waiting for VLC's library before the load")
            Task { @MainActor [weak self] in
                await Self.awaitLibrary()
                guard let self, self.loadGeneration == generation else { return }
                self.log("VLC's library ready after \(String(format: "%.1f", Date().timeIntervalSince(began)))s; loading")
                self.performLoad(item, options: options)
            }
            return
        }
        performLoad(item, options: options)
    }

    /// How many times the stream has been reopened on its own since the last `load`. Three tries
    /// over about half a minute with no joy means the server is really gone; the viewer gets the
    /// error card and Retry instead.
    private var recoveries = 0
    public static let reconnectTries = 3
    /// The waits before the second and third tries, so the three span 30 s or more even when the
    /// server refuses at once (a NAS waking, Wi-Fi reassociating after the iPad slept).
    private static let reconnectDelays: [TimeInterval] = [10, 20]
    private var reconnectTimer: Task<Void, Never>?
    /// While a dropped stream is being reopened: the attempt number (1-based), for the player to
    /// show "Reconnecting to …". Nil once the stream ticks again or the engine gives up.
    @Published public private(set) var reconnecting: Int?

    /// Reopens the current stream at the current position: a fresh VLC input and, for SMB and WebDAV,
    /// a fresh connection. Used when the stream dies mid-play (a NAS that dropped the session, Wi-Fi
    /// that came and went); the alternative was a player spinning on a dead socket forever.
    private func reconnect(at position: TimeInterval? = nil) {
        guard var current = item else { return }
        reconnectTimer?.cancel(); reconnectTimer = nil
        guard recoveries < Self.reconnectTries else {
            let host = current.url.host.map { " to \($0)" } ?? ""
            log("gave up reconnecting\(host) after \(Self.reconnectTries) tries")
            stopRequested = true
            player.stop()
            reconnecting = nil
            setStatus(.failed("Lost the connection\(host) and couldn't get it back. Check the server, then retry."))
            return
        }
        recoveries += 1
        reconnecting = recoveries
        connectionLost = false
        current.startAt = max(0, position ?? clock.time)
        log("reconnect \(recoveries)/\(Self.reconnectTries) at \(Int(current.startAt))s: \(Diagnostics.safe(current.url))")
        performLoad(current, options: options)
    }

    /// A reconnect that could not open (VLC's error before anything played, or the open timing out):
    /// the server, or the Wi-Fi after a wake, is not back yet. The next try comes after a wait, at
    /// the same position; after the last one the error card.
    private func reconnectAgainLater() {
        guard let item else { return }
        guard recoveries < Self.reconnectTries else { reconnect(); return }   // reports the give-up
        let delay = Self.reconnectDelays[min(recoveries - 1, Self.reconnectDelays.count - 1)]
        openWatchdog?.cancel()   // the failed open is dealt with here; its watchdog must not reload on top
        let opened = loadedAt
        log("reconnect \(recoveries)/\(Self.reconnectTries) could not open; trying again in \(Int(delay))s")
        setStatus(.buffering)
        reconnectTimer = Task { @MainActor [weak self] in
            // The wait ends early once the server answers again: no point sitting out the rest.
            let until = Date().addingTimeInterval(delay)
            while Date() < until, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if let t = StreamHost.target(for: item.url), await SourceDiscovery.tcpOpen(t.host, t.port, timeout: 1.5) { break }
            }
            guard let self, !Task.isCancelled, self.loadedAt == opened, self.status == .buffering else { return }
            self.reconnect(at: item.startAt)
        }
    }

    private func performLoad(_ item: PlaybackItem, options: PlaybackOptions) {
        stop(forReload: true)
        if player.state == .stopping { rebuildPlayer(reason: "previous input still stopping") }
        log("load \(Diagnostics.safe(item.url)) startAt=\(Int(item.startAt))s hw=\(options.hardwareDecoding) cache=\(options.networkCachingMS)ms")
        self.item = item
        self.options = options
        verifyOnNextPlay = false
        #if canImport(UIKit)
        clockStaleAfterInterruption = false
        #endif
        pausedAt = nil
        tracksLoaded = false
        isAudioOnly = false
        probed = false
        appliedStart = false
        resumeConfirmed = false
        resumeAttempts = 0
        userChoseSubtitle = false
        stopRequested = false
        hasPlayed = false

        guard let media = VLCMedia(url: item.url) else { setStatus(.failed("VLC couldn't open this URL.")); return }
        media.addOption(":network-caching=\(options.networkCachingMS)")
        media.addOption(":file-caching=1000")
        // Keep VLC's default clock. The scaffold disabled clock sync and jitter handling, which made a
        // decoder that fell behind drop every frame as late, forever, while audio played on: the
        // frozen-picture-with-sound report. Late frames are shown rather than dropped, so a slow
        // stretch catches up visibly instead of freezing.
        if options.allowFrameDrops {
            media.addOption(":drop-late-frames")
            media.addOption(":skip-frames")
        } else {
            media.addOption(":no-drop-late-frames")
            media.addOption(":no-skip-frames")
        }
        // On Apple platforms VLC's hardware decoding is its own "videotoolbox" decoder module, not an
        // ffmpeg acceleration: it outranks ffmpeg for H.264 and HEVC when nothing is pinned, and hands
        // the display hardware surfaces. Pinning ffmpeg (`:codec=avcodec`, the plan's recipe) kept that
        // module out of the running, so every title was decoded on the CPU, 10-bit HEVC with a
        // software colour conversion on top, which is what stalled the picture on the iPad. Off (or a
        // codec whose hardware output is wrong, see `needsSoftwareDecoding`), ffmpeg decodes in software.
        if !options.hardwareDecoding {
            media.addOption(":codec=avcodec")
            media.addOption(":avcodec-hw=none")
        }
        if let lang = options.preferredAudioLanguage { media.addOption(":audio-language=\(lang)") }
        // Subtitle style (freetype renderer). Set per media so a change in Settings reaches the next play.
        media.addOption(":sub-text-scale=\(options.subtitleScale)")
        media.addOption(":freetype-color=\(options.subtitleColor)")
        media.addOption(":freetype-background-opacity=\(options.subtitleBackground ? 160 : 0)")
        media.addOption(":freetype-outline-thickness=\(options.subtitleBackground ? 0 : 4)")
        if options.subtitleMargin > 0 { media.addOption(":sub-margin=\(options.subtitleMargin)") }
        // Asking VLC for a subtitle language makes it switch that track on, so only do it when subtitles
        // should be on by default; the preference is still used to pick a track when the user turns them on.
        if options.subtitlesOnByDefault, let lang = options.preferredSubtitleLanguage { media.addOption(":sub-language=\(lang)") }
        if options.dialogueBoost {
            // VLC's dynamic range compressor, set to lift quiet dialogue without letting the loud parts
            // clip: squash anything over −20 dB by 8:1 and add 12 dB back. The usual "night mode".
            media.addOption(":audio-filter=compressor")
            media.addOption(":compressor-rms-peak=0.0")
            media.addOption(":compressor-attack=25")
            media.addOption(":compressor-release=100")
            media.addOption(":compressor-threshold=-20")
            media.addOption(":compressor-ratio=8")
            media.addOption(":compressor-knee=2.5")
            media.addOption(":compressor-makeup-gain=12")
        }
        player.media = media
        loadedAt = Date()
        setStatus(.opening)
        player.play()
        for sub in item.externalSubtitles { addExternalSubtitle(sub) }
        startOpenWatchdog()
        startStallWatchdog()
    }

    public func play() {
        guard playerIfMade != nil else { return }   // nothing loaded yet: nothing to resume
        if verifyOnNextPlay { flushDisplayLayerIfNeeded() }
        #if canImport(UIKit)
        // The session may have been taken while we were paused (another app's audio, a suspension);
        // activating an active session is free, and a dead one is why the sound goes.
        try? AVAudioSession.sharedInstance().setActive(true)
        let check = verifyOnNextPlay || sessionLostWhileAway
        sessionLostWhileAway = false
        #else
        let check = verifyOnNextPlay
        #endif
        // The stall clock restarts here too: on a hot device the watchdog only looks every 15 s, which
        // is longer than its 8 s stall threshold.
        lastProgressAt = Date(); lastPicturesAt = Date(); lastAudioAt = Date()
        player.play()
        let pauseLength = pausedAt.map { Date().timeIntervalSince($0) } ?? 0
        pausedAt = nil
        var staleReason: String?
        if pauseLength > Self.longPause { staleReason = "paused for \(Int(pauseLength))s" }
        #if canImport(UIKit)
        if clockStaleAfterInterruption { clockStaleAfterInterruption = false; staleReason = "audio session was taken during the pause" }
        #endif
        if let staleReason { freshClock(staleReason) }
        if check { verifyOnNextPlay = false; verifyOutput() }
    }

    /// Seeks to where playback is, which gives VLC a new clock context and a new start for its audio
    /// output: after a long pause, and when the audio route changes mid-play (Bluetooth headphones
    /// connecting or reconnecting with a different latency left the sound ahead of the picture).
    public func freshClock(_ reason: String) {
        guard let player = playerIfMade else { return }
        let t = clock.time
        log("\(reason); seeking to \(Int(t))s so VLC starts a fresh clock")
        player.time = VLCTime(int: Int32(t * 1000))
        ignoreTicksUntil = Date().addingTimeInterval(0.6)
        lastSeekAt = Date()
        startSeekWatchdog(target: t)
    }
    public func pause() { playerIfMade?.pause() }
    public func togglePlayPause() { (playerIfMade?.isPlaying ?? false) ? pause() : play() }

    /// Writes the picture on screen to `path` as a PNG, `width` across with the aspect kept, on
    /// VLC's video thread: the file appears a moment later. Free frames for the scrubber strip.
    public func saveSnapshot(to path: String, width: Int) {
        guard player.hasVideoOut else { return }
        player.saveVideoSnapshot(at: path, withWidth: Int32(width), andHeight: 0)
    }

    public func seek(to seconds: TimeInterval) {
        let clamped = max(0, min(seconds, duration > 0 ? duration : seconds))
        onUserSeek?(clock.time, clamped)
        guard let player = playerIfMade else { return }
        player.time = VLCTime(int: Int32(clamped * 1000))
        clock.time = clamped
        // VLC keeps reporting the old position for a few ticks after a seek; don't let those drag the
        // scrubber back before the jump lands.
        ignoreTicksUntil = Date().addingTimeInterval(0.6)
        lastSeekAt = Date()
        startSeekWatchdog(target: clamped)
    }
    private var ignoreTicksUntil = Date.distantPast
    private var lastTickAt = Date.distantPast
    private var lastSeekAt = Date.distantPast
    private var loadedAt = Date.distantPast
    private var seekWatchdog: Task<Void, Never>?
    private var openWatchdog: Task<Void, Never>?
    private var stallWatchdog: Task<Void, Never>?

    /// Output progress: pictures shown plus audio buffers played. VLC's clock (and so the time ticks)
    /// keeps running while the demuxer is blocked on a dead socket, so the position is no guide to a
    /// stall; this counter is. `lastProgressTime` is where the picture actually froze, which is where
    /// a reconnect should resume, not where the runaway clock got to.
    private var lastProgressCount = 0
    private var lastProgressAt = Date.distantPast
    private var lastProgressTime: TimeInterval = 0
    /// Pictures alone: a stalled video decoder leaves the audio running, which the combined count
    /// would read as progress. Ten seconds without a new picture while audio advances is a video stall.
    private var lastPictures = 0
    private var lastPicturesAt = Date.distantPast
    private var lastPicturesTime: TimeInterval = 0
    /// Sound alone, likewise: a dead audio renderer leaves the picture moving in silence.
    private var lastAudio = 0
    private var lastAudioAt = Date.distantPast
    /// The clock at the last check, for sound-only streams.
    private var lastClock = -1

    /// Coming back to the foreground (after PiP, the lock screen or another app): if VLC says it is
    /// playing but nothing reaches the output within a few seconds, the socket died while we were away.
    /// Reconnect now rather than leaving the viewer to wait for the stall watchdog.
    public func verifyPlaybackAfterForeground() {
        flushDisplayLayerIfNeeded()
        rebuildPictureInPictureIfNeeded()
        // Paused while away: the check runs once play resumes, when the output would show.
        if status == .paused { verifyOnNextPlay = true; return }
        guard status == .playing else { return }
        verifyOutput()
    }
    private var verifyOnNextPlay = false

    /// VLC paints through an AVSampleBufferDisplayLayer. When the app goes to the background (the home
    /// gesture or another app; the lock screen is kinder) iOS interrupts that layer and marks it as
    /// needing a flush; until it gets one nothing enqueued shows, so the picture stays black while VLC
    /// counts every frame as displayed. This VLCKit build only handles the interruption for its OpenGL
    /// view, not this one, so the flush is done here on the way back to the foreground.
    private func flushDisplayLayerIfNeeded() {
        #if canImport(UIKit)
        guard let root = playerIfMade?.drawable as? UIView else { return }
        let layers = Self.displayLayers(in: root)
        log("display layers on return: \(layers.map { "status \($0.status.rawValue) flush \($0.requiresFlushToResumeDecoding) ready \($0.isReadyForMoreMediaData)" }.joined(separator: "; "))")
        for layer in layers {
            let failed = layer.status == .failed
            guard failed || layer.requiresFlushToResumeDecoding else { continue }
            log("display layer \(failed ? "failed (\(layer.error?.localizedDescription ?? "no error"))" : "needs a flush") after the background; flushing")
            layer.flush()
            if failed, layer === pip.layer { pip.needsRebuild = "the display layer had failed" }
        }
        #endif
    }

    #if canImport(UIKit)
    private static func displayLayers(in view: UIView) -> [AVSampleBufferDisplayLayer] {
        var found: [AVSampleBufferDisplayLayer] = []
        if let l = view.layer as? AVSampleBufferDisplayLayer { found.append(l) }
        for sub in view.subviews { found += displayLayers(in: sub) }
        return found
    }
    #endif

    /// Four seconds from now, playback must have put pictures on screen and sound through the
    /// speaker. The background kills either output on its own: the display layer is interrupted and
    /// left black while VLC counts every frame as shown, and the audio renderer beside it is
    /// interrupted the same way and swallows every buffer while the picture moves on in silence.
    /// If either is stuck, the item is reopened at the current position.
    private func verifyOutput() {
        guard let player = playerIfMade, let stats = player.media?.statistics else { return }
        let hasVideo = !player.videoTracks.isEmpty, hasAudio = hasSelectedAudio
        let pictures = Int(stats.displayedPictures), audio = Int(stats.playedAudioBuffers)
        let position = clock.time
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, self.status == .playing, let now = self.player.media?.statistics else { return }
            let noPicture = hasVideo && Int(now.displayedPictures) == pictures
            // The audio counter is only evidence once it has moved: some outputs never count.
            let noSound = hasAudio && audio > 0 && Int(now.playedAudioBuffers) == audio
            guard noPicture || noSound else { return }
            log("no \([noPicture ? "picture" : nil, noSound ? "sound" : nil].compactMap { $0 }.joined(separator: " or ")) since returning to the foreground (shown \(now.displayedPictures), played \(now.playedAudioBuffers)); reconnecting at \(Int(position))s")
            self.reconnect(at: position)
        }
    }
    /// Whether an audio track is playing, so sound is expected along with the picture.
    private var hasSelectedAudio: Bool { guard let player = playerIfMade else { return false }; return !player.audioTracks.isEmpty && player.audioTracks.contains { $0.isSelected } }

    // MARK: - A lost connection, noticed while the buffer still plays

    /// True while the network read behind a playing stream has stopped and its server does not
    /// answer: what plays is the buffer. The player says so; the engine keeps asking and reopens
    /// the stream the moment the server answers.
    @Published public private(set) var connectionLost = false
    private var lastReadBytes: Int32 = 0
    private var lastReadAt = Date.distantPast
    private var demuxAtLastRead: Int32 = 0
    private var probingServer = false

    /// VLC plays on from its buffer after the socket under it dies, so the picture is the last
    /// thing to know: by the time output stops the viewer has lost the buffer's worth of warning,
    /// then waited out the stall watchdog. The network side knows at once: the bytes read from
    /// the server stand still while the demuxer goes on eating. Five seconds of that with more
    /// than a megabyte eaten is a dead socket (a full buffer is refilled as it drains, so a live
    /// one never shows it), except in the file's last minutes, when everything has been read.
    /// Then the server is asked whether it still answers: if it does the session alone died
    /// (Wi-Fi moved to another access point, the NAS dropped it) and the stream is reopened now,
    /// a second or two of spinner instead of a freeze; if not, the buffer plays on under a notice
    /// and the question is asked again every pass.
    private func watchNetworkRead(read: Int32, demux: Int32) {
        if read != lastReadBytes {
            lastReadBytes = read; lastReadAt = Date(); demuxAtLastRead = demux
            if connectionLost { connectionLost = false; log("network read resumed") }
            return
        }
        let idle = Date().timeIntervalSince(lastReadAt)
        let eaten = Int(demux &- demuxAtLastRead)
        guard !probingServer, let target = item.flatMap({ StreamHost.target(for: $0.url) }), !player.videoTracks.isEmpty,
              idle > 5, eaten > 1_000_000 || connectionLost,
              duration <= 0 || duration - time > 180,
              Date().timeIntervalSince(lastSeekAt) > 15, Date().timeIntervalSince(loadedAt) > 15 else { return }
        probingServer = true
        let opened = loadedAt
        Task { @MainActor [weak self] in
            let answers = await SourceDiscovery.tcpOpen(target.host, target.port, timeout: 1.5)
            guard let self else { return }
            self.probingServer = false
            guard self.loadedAt == opened, self.status == .playing, self.player.media?.statistics.readBytes == self.lastReadBytes else { return }
            if answers {
                log("network read stood still for \(Int(idle))s with \(eaten / 1_000_000) MB of buffer played; \(target.host) answers, so the session is dead: reopening before the buffer runs out")
                self.connectionLost = false
                self.reconnect(at: self.clock.time)
            } else if !self.connectionLost {
                log("network read stood still for \(Int(idle))s with \(eaten / 1_000_000) MB of buffer played; \(target.host) does not answer: playing the buffer and waiting for it")
                self.connectionLost = true
            }
        }
    }

    /// If nothing has been shown or played for 8 s while VLC still claims to be playing, the connection
    /// has died underneath it (VLC itself waits forever): reopen at the last position that played.
    /// Checked every 2 s so a dead share costs the viewer seconds, not a quarter of a minute.
    /// Paused, the end of the stream and seeks are left alone; the seek watchdog has its own recovery.
    private func startStallWatchdog() {
        stallWatchdog?.cancel()
        lastProgressCount = 0
        lastProgressAt = Date()
        lastPictures = 0
        lastPicturesAt = Date()
        lastAudio = 0
        lastAudioAt = Date()
        lastReadBytes = 0; lastReadAt = Date(); demuxAtLastRead = 0; connectionLost = false
        stallWatchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // Reading VLC's statistics is cheap, but a hot device gets left alone as much as possible.
                let hot: Bool = { switch ProcessInfo.processInfo.thermalState { case .serious, .critical: true; default: false } }()
                try? await Task.sleep(for: .seconds(hot ? 15 : 2))
                guard let self, !Task.isCancelled else { return }
                guard self.status == .playing, let stats = self.player.media?.statistics else {
                    // Paused, opening or buffering: no output is expected, so the stall clock starts again
                    // from here. Otherwise a long pause reads as "no output for 400s" the moment play resumes.
                    self.lastProgressAt = Date(); self.lastPicturesAt = Date(); self.lastAudioAt = Date(); self.lastReadAt = Date()
                    continue
                }
                self.watchNetworkRead(read: stats.readBytes, demux: stats.demuxReadBytes)
                let pictures = Int(stats.displayedPictures)
                let audio = Int(stats.playedAudioBuffers)
                // Sound alone (an audiobook): the output takes buffers in bursts seconds apart and the
                // reads come in bursts too, so between them nothing counts and a live stream would
                // read as dead. The clock moving is progress there, with a longer threshold; a dead
                // socket still shows as a clock that has stopped, since the audio clock follows the
                // samples played.
                let audioOnly = self.player.videoTracks.isEmpty
                let clockNow = Int(self.clock.time)
                let count = pictures + audio + (audioOnly ? Int(stats.decodedAudio) + Int(stats.demuxReadBytes / 1024) + (clockNow != self.lastClock ? 1 + self.lastProgressCount : 0) : 0)
                self.lastClock = clockNow
                // With the connection already known to be lost, the end of the buffer needs no long wait.
                let stallAfter: TimeInterval = audioOnly ? 20 : (self.connectionLost ? 3 : 8)
                if audio != self.lastAudio {
                    self.lastAudio = audio; self.lastAudioAt = Date()
                } else if self.hasSelectedAudio, self.lastAudio > 0, pictures != self.lastPictures,
                          Date().timeIntervalSince(self.lastAudioAt) > 6, Date().timeIntervalSince(self.lastSeekAt) > 15 {
                    log("audio stalled: no sound for \(Int(Date().timeIntervalSince(self.lastAudioAt)))s while the picture ran (decoded \(stats.decodedAudio), played \(stats.playedAudioBuffers), lost \(stats.lostAudioBuffers)); reloading at \(Int(self.clock.time))s")
                    self.reconnect(at: self.clock.time)
                    continue
                }
                if pictures != self.lastPictures {
                    self.lastPictures = pictures; self.lastPicturesAt = Date(); self.lastPicturesTime = self.clock.time
                } else if !self.player.videoTracks.isEmpty, count != self.lastProgressCount,
                          Date().timeIntervalSince(self.lastPicturesAt) > 6, Date().timeIntervalSince(self.lastSeekAt) > 15,
                          !self.isPictureInPictureActive {
                    log("video stalled: no picture for \(Int(Date().timeIntervalSince(self.lastPicturesAt)))s while audio ran (decoded \(stats.decodedVideo), shown \(stats.displayedPictures), lost \(stats.lostPictures), read \(stats.demuxReadBytes / 1_000_000) MB); reloading at \(Int(self.lastPicturesTime))s")
                    self.reconnect(at: self.lastPicturesTime)
                    continue
                }
                if count != self.lastProgressCount {
                    self.lastProgressCount = count
                    self.lastProgressAt = Date()
                    self.lastProgressTime = self.clock.time
                    continue
                }
                if Date().timeIntervalSince(self.lastProgressAt) > stallAfter, Date().timeIntervalSince(self.lastSeekAt) > 15 {
                    log("stalled: no output for \(Int(Date().timeIntervalSince(self.lastProgressAt)))s, clock says \(Int(self.clock.time))s, last played \(Int(self.lastProgressTime))s (shown \(stats.displayedPictures), played \(stats.playedAudioBuffers), decoded audio \(stats.decodedAudio), read \(stats.demuxReadBytes / 1024) KB)")
                    self.reconnect(at: self.lastProgressTime)
                }
            }
        }
    }

    /// libvlc never times out an open on its own: an SMB server that has gone away, or a Wi-Fi link that
    /// dropped while the app was in the background, leaves the input thread blocked in the network with
    /// the spinner up and no way to retry. VLC even reports "buffering/playing" while blocked, so the
    /// test is whether a single position tick has arrived since the load, not the state. After 20 s
    /// without one, stop (which interrupts the blocked open) and report which host did not answer.
    private func startOpenWatchdog() {
        openWatchdog?.cancel()
        let issuedAt = Date()
        openWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard let self, !Task.isCancelled, self.lastTickAt < issuedAt else { return }
            guard self.status != .paused, self.status != .idle, self.status != .ended else { return }
            if case .failed = self.status { return }
            let target = self.item?.url.host.map { "on \($0)" } ?? "the file"
            log("open timed out after 20s \(target)")
            self.openTimeouts += 1
            if self.openTimeouts == 1, let current = self.item {
                // First timeout: assume the player wedged (it usually has, when the share answered the
                // pre-flight connect) and try once more on a fresh one before blaming the server.
                self.rebuildPlayer(reason: "open timed out")
                self.performLoad(current, options: self.options)
                return
            }
            self.stopRequested = true
            self.player.stop()
            // During a reconnect the timeout is one failed try, not the verdict.
            if self.recoveries > 0 { self.reconnectAgainLater(); return }
            self.setStatus(.failed("No response opening \(target) after 20 seconds. Check the server is on and reachable, then retry."))
        }
    }

    /// Seeking over SMB with libvlc 4 sometimes never comes back: the player sits in "buffering" and no
    /// time tick follows. If nothing has ticked a few seconds after a seek, try the seek another way;
    /// if that fails too, reload the stream at the target, which always works.
    private func startSeekWatchdog(target: TimeInterval) {
        seekWatchdog?.cancel()
        let issuedAt = Date()
        seekWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled, self.status != .paused, self.status != .idle, self.status != .ended else { return }
            if self.lastTickAt < issuedAt {
                if self.duration > 0 { self.player.position = target / self.duration } else { self.player.time = VLCTime(int: Int32(target * 1000)) }
                self.player.play()
            }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, self.status != .paused, self.status != .idle, self.status != .ended else { return }
            if self.lastTickAt < issuedAt, var current = self.item {
                log("seek to \(Int(target))s never landed; reloading there")
                current.startAt = target
                self.performLoad(current, options: self.options)
            }
            self.seekWatchdog = nil
        }
    }

    public func skip(by seconds: TimeInterval) { seek(to: time + seconds) }

    public func setRate(_ rate: Float) {
        playerIfMade?.rate = rate
        self.rate = rate
    }

    public func selectAudioTrack(_ id: Int?) {
        if let id, vlcAudioTracks.indices.contains(id) {
            vlcAudioTracks[id].isSelectedExclusively = true
        } else {
            player.deselectAllAudioTracks()
        }
        currentAudioTrack = id
    }

    public func selectSubtitleTrack(_ id: Int?) {
        userChoseSubtitle = true
        applySubtitleTrack(id)
    }

    private func applySubtitleTrack(_ id: Int?) {
        if let id, vlcSubtitleTracks.indices.contains(id) {
            vlcSubtitleTracks[id].isSelectedExclusively = true
        } else {
            player.deselectAllTextTracks()
        }
        currentSubtitleTrack = id
    }

    public func setSubtitleDelay(_ seconds: TimeInterval) {
        playerIfMade?.currentVideoSubTitleDelay = Int(seconds * 1_000_000)
        subtitleDelay = seconds
    }

    public func setAudioDelay(_ seconds: TimeInterval) {
        playerIfMade?.currentAudioPlaybackDelay = Int(seconds * 1_000_000)
        audioDelay = seconds
    }

    /// `select` switches to the file once VLC has added it as a track (it arrives through the track
    /// callbacks a moment later), for a subtitle the viewer just downloaded.
    public func addExternalSubtitle(_ url: URL) { addExternalSubtitle(url, select: false) }
    public func addExternalSubtitle(_ url: URL, select: Bool) {
        if select { userChoseSubtitle = true; selectNextAddedSubtitle = true }
        player.addPlaybackSlave(url, type: .subtitle, enforce: select)
    }
    private var selectNextAddedSubtitle = false

    /// Stops for good: the PiP window closes too. A load uses `stop(forReload:)` and keeps it.
    public func stop() {
        #if canImport(UIKit)
        if isPictureInPictureActive { log("stopping; closing the PiP window"); pip.stop() }
        #endif
        stop(forReload: false)
    }
    private func stop(forReload: Bool) {
        seekWatchdog?.cancel(); seekWatchdog = nil
        if !forReload { reconnectTimer?.cancel(); reconnectTimer = nil; reconnecting = nil; connectionLost = false }
        guard let player = playerIfMade else { setStatus(.idle); return }   // nothing was ever made
        openWatchdog?.cancel()
        stallWatchdog?.cancel()
        if player.state != .stopped {
            stopRequested = true
            player.stop()
        }
        setStatus(.idle)
        clock.time = 0
        clock.duration = 0
        rate = 1
        audioTracks = []
        subtitleTracks = []
        vlcAudioTracks = []
        vlcSubtitleTracks = []
        chapters = []
        currentAudioTrack = nil
        currentSubtitleTrack = nil
        // The PiP controller and its state stay: the next load hands it the new display layer.
    }

    private var fillEnabled = false
    private var appliedFill: (fill: Bool, width: Int, height: Int)?

    /// Fit letterboxes inside the drawable (VLC's default). Fill crops the picture to the drawable's
    /// aspect ratio so it covers the screen. VLCKit 4 replaced the `videoCropGeometry` string with a
    /// crop *ratio*, which is all Fill ever needed (points vs pixels doesn't matter for a ratio).
    public func setFill(_ fill: Bool) {
        fillEnabled = fill
        applyFill()
    }

    /// Re-applies the current Fit/Fill choice. `VLCVideoView` calls it whenever the drawable is laid out.
    public func drawableDidLayout() { applyFill(); attachDisplayLayerIfNeeded() }

    /// Only touches VLC when the answer changes: every layout pass calls this, and reconfiguring the
    /// video output each time made the whole player stutter.
    private func applyFill() {
        guard let player = playerIfMade else { return }
        let view = player.drawable as? PlatformView
        let w = Int((view?.bounds.width ?? 0).rounded()), h = Int((view?.bounds.height ?? 0).rounded())
        let wanted = (fill: fillEnabled && w > 0 && h > 0, width: w, height: h)
        if let applied = appliedFill, applied.fill == wanted.fill, !wanted.fill || (applied.width == w && applied.height == h) { return }
        appliedFill = wanted
        player.scaleFactor = 0
        if wanted.fill { player.setCropRatioWithNumerator(UInt32(w), denominator: UInt32(h)) } else { player.setCropRatioWithNumerator(0, denominator: 0) }
    }

    // MARK: - Picture in Picture

    /// VLC paints through an AVSampleBufferDisplayLayer in a view it inserts into the drawable at
    /// the first picture of every load. Reel's PiP controller takes that layer as its content; a
    /// later layer (the next episode's) replaces it, and an open window carries on. Called on every
    /// layout of the drawable and on every status change, since the view appears without notice.
    private func attachDisplayLayerIfNeeded() {
        #if canImport(UIKit)
        // The newest view is the last one: the old display's view can still be there for a moment.
        guard let root = playerIfMade?.drawable as? UIView, let layer = Self.displayLayers(in: root).last else { return }
        pip.attach(layer)
        if !canStartPictureInPicture { canStartPictureInPicture = true }
        rebuildPictureInPictureIfNeeded()
        #endif
    }

    /// A controller marked for a remake gets one at a good moment only: playing, in the foreground,
    /// no window open (see `ReelPictureInPicture.needsRebuild`).
    private func rebuildPictureInPictureIfNeeded() {
        #if canImport(UIKit)
        guard let reason = pip.needsRebuild, !isPictureInPictureActive, status == .playing, UIApplication.shared.applicationState == .active else { return }
        pip.rebuild(reason: reason)
        #endif
    }

    public func startPictureInPicture() {
        #if canImport(UIKit)
        log("PiP start asked: layer \(pip.hasLayer ? "present" : "none"), possible \(pip.isPossible), active \(isPictureInPictureActive)")
        guard !isPictureInPictureActive else { return }
        pip.update(playing: Self.countsAsPlaying(status), time: clock.time, duration: clock.duration)
        pip.start()
        #endif
    }

    public func stopPictureInPicture() {
        #if canImport(UIKit)
        guard isPictureInPictureActive else { return }
        pip.stop()
        #endif
    }

    /// If the inline video output did not survive the PiP window closing, reload the same item at the
    /// current position so the picture comes back without the user restarting the app.
    private func recoverAfterPictureInPicture() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            guard var current = item, !isPictureInPictureActive else { return }
            let broken = !player.hasVideoOut || player.state == .stopped || player.state == .stopping
            guard broken else { return }
            current.startAt = max(0, time)
            load(current, options: options)
        }
    }

    // MARK: - VLCMediaPlayerDelegate

    nonisolated public func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        Task { @MainActor in self.handleStateChange(newState) }
    }

    nonisolated public func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor in self.handleTimeChange() }
    }

    nonisolated public func mediaPlayerLengthChanged(_ length: Int64) {
        Task { @MainActor in
            if length > 0, self.status != .idle { self.clock.duration = TimeInterval(length) / 1000 }
            #if canImport(UIKit)
            self.pip.update(playing: Self.countsAsPlaying(self.status), time: self.clock.time, duration: self.clock.duration)
            #endif
        }
    }

    nonisolated public func mediaPlayerTrackAdded(_ trackId: String, with trackType: VLCMedia.TrackType) {
        Task { @MainActor in self.loadTracks() }   // subtitle streams often arrive after the audio ones
    }

    nonisolated public func mediaPlayerTrackSelected(_ trackType: VLCMedia.TrackType, selectedId: String, unselectedId: String) {
        Task { @MainActor in self.syncSelection() }
    }

    nonisolated public func mediaPlayerChapterChanged(_ aNotification: Notification) {
        Task { @MainActor in if self.chapters.isEmpty { self.loadChapters() } }
    }

    private func handleStateChange(_ state: VLCMediaPlayerState) {
        switch state {
        case .opening: setStatus(.opening)
        case .buffering:
            // VLC reports buffering for a paused player too (a seek, a flush); that is still paused, and
            // the viewer wants the play button, not a spinner over a picture that is not moving.
            if status == .paused, !player.isPlaying { break }
            setStatus(player.isPlaying && lastTickAt >= loadedAt ? .playing : .buffering)
        case .playing:
            setStatus(.playing)
            hasPlayed = true
            if !tracksLoaded { loadTracks() }
            attemptResumeIfNeeded(now: time)
        case .paused: setStatus(.paused)
        case .stopping, .stopped:
            // VLC 4 has no "ended" state: a stream that runs out goes stopping → stopped on its own.
            // Only our own `stop()` sets `stopRequested`, so anything else after playback began is the
            // end. `hasPlayed` also filters the stop events of the *previous* media, which can land
            // after `load()` has already moved on (stop is asynchronous in libvlc 4).
            guard !stopRequested, hasPlayed else { break }
            // A stop right after the PiP window closed is VLC tearing down its PiP output, not the end
            // of the film: hold as paused and let the PiP recovery reload the picture.
            if isPictureInPictureActive || pipEndedRecently { setStatus(.paused); recoverAfterPictureInPicture(); break }
            // A stop well short of the end is the stream dying (the server dropped the connection, or
            // the SMB socket died while the iPad slept and the first read after the resume failed),
            // not the film finishing: reopen where we were rather than marking it watched. Checked at
            // `.stopping` as well as `.stopped`: the socket case arrives as stopping first, and
            // treating that as the end dropped the viewer back to Home as they pressed play.
            if duration > 0, duration - time > 20 { log("stream \(state == .stopped ? "stopped" : "stopping") \(Int(duration - time))s before the end"); reconnect(); break }
            setStatus(.ended)
            canStartPictureInPicture = false
        case .error:
            log("VLC error state (hasPlayed=\(hasPlayed))")
            if hasPlayed, time > 0 { reconnect(); break }
            if recoveries > 0 { reconnectAgainLater(); break }
            setStatus(.failed("VLC couldn't play this file."))
        @unknown default: break
        }
    }

    /// Resume by seeking once the stream is actually playing and seekable (libvlc 4 drops earlier seeks).
    /// Confirmed when a tick lands near the target; retried a few times with different mechanisms;
    /// after that we give up and accept that the viewer is watching from the start. Returns true when a
    /// seek was just issued, so the caller skips this tick.
    @discardableResult
    private func attemptResumeIfNeeded(now: TimeInterval) -> Bool {
        guard let item, item.startAt > 0, !resumeConfirmed else { return false }
        let start = item.startAt
        if now >= start - 5 { resumeConfirmed = true; return false }
        guard player.isSeekable, now > 0.3, Date().timeIntervalSince(lastResumeAttempt) > 1.2 else { return false }
        lastResumeAttempt = Date()
        resumeAttempts += 1
        switch resumeAttempts {
        case 1: player.time = VLCTime(int: Int32(start * 1000))
        case 2: if duration > 0 { player.position = start / duration } else { player.time = VLCTime(int: Int32(start * 1000)) }
        case 3: player.jump(withOffset: Int32((start - now) * 1000))
        default: resumeConfirmed = true; return false   // give up: progress saves resume, from wherever we are
        }
        clock.time = start
        ignoreTicksUntil = Date().addingTimeInterval(0.6)
        return true
    }

    private func handleTimeChange() {
        // A tick that arrives after a stop (VLC stops asynchronously) would put the old position and
        // length back on a clock that reads zero on purpose; the progress saver trusts that zero.
        guard status != .idle else { return }
        // VLC reports time many times a second; publishing each one redraws the scrubber for nothing.
        let now = TimeInterval(player.time.intValue) / 1000
        lastTickAt = Date()
        openWatchdog?.cancel()
        // Half a minute of steady playback after a reconnect earns a fresh allowance for the next drop.
        if recoveries > 0, Date().timeIntervalSince(loadedAt) > 30 { recoveries = 0 }
        if reconnecting != nil { reconnecting = nil }
        if status == .buffering { setStatus(.playing) }
        #if canImport(UIKit)
        pip.update(playing: Self.countsAsPlaying(status), time: now, duration: clock.duration)
        // In the background UIKit lays nothing out, so the new display view after a load is only
        // noticed here, on the ticks (a scan of three views).
        if Date().timeIntervalSince(loadedAt) < 30 { attachDisplayLayerIfNeeded() }
        #endif
        if attemptResumeIfNeeded(now: now) { return }
        if Date() < ignoreTicksUntil { return }
        if abs(now - clock.time) >= 0.2 { clock.time = now }
        if let length = playerIfMade?.media?.length.intValue, length > 0 {
            let seconds = TimeInterval(length) / 1000
            if seconds != clock.duration { clock.duration = seconds }
        }
        if !tracksLoaded, now > 0.5 { loadTracks() }
        if status == .buffering { setStatus(.playing) }
    }

    /// Track lists are only reliable once the ES have been added, so this runs lazily and re-runs
    /// until it finds something.
    private func loadTracks() {
        vlcAudioTracks = player.audioTracks
        vlcSubtitleTracks = player.textTracks

        // Every @Published assignment redraws the whole player and rebuilds its gesture recognisers, and
        // VLC fires track events many times while a stream opens, so only publish actual changes.
        let newAudio = vlcAudioTracks.enumerated().map { i, t in
            MediaTrack(id: i, name: t.trackName, language: t.language ?? Self.language(in: t.trackName), codec: t.codecName(), channels: t.audio.map { Int($0.channelsNumber) })
        }
        let newSubs = vlcSubtitleTracks.enumerated().map { i, t in
            MediaTrack(id: i, name: t.trackName, language: t.language ?? Self.language(in: t.trackName), isForced: t.trackName.localizedCaseInsensitiveContains("forced"))
        }
        if newAudio != audioTracks { audioTracks = newAudio }
        let audioOnly = !newAudio.isEmpty && player.videoTracks.isEmpty
        if audioOnly != isAudioOnly { isAudioOnly = audioOnly }
        if !probed, let key = item?.itemKey, !newAudio.isEmpty || !player.videoTracks.isEmpty {
            probed = true
            let video = player.videoTracks.first.map { $0.codecName() }
            let audio = newAudio.map { [$0.codec, $0.channels.map { Self.channelLabel($0) }].compactMap { $0 }.joined(separator: " ") }.filter { !$0.isEmpty }
            let subs = newSubs.isEmpty ? nil : "\(newSubs.count) embedded" + (newSubs.compactMap(\.language).isEmpty ? "" : " (" + Array(Set(newSubs.compactMap(\.language))).sorted().joined(separator: ", ") + ")")
            onProbe?(key, Probe(videoCodec: video?.isEmpty == false ? video : nil, audio: audio.isEmpty ? nil : Array(Set(audio)).joined(separator: " · "), subtitles: subs, duration: clock.duration))
        }
        if newSubs.count > subtitleTracks.count, selectNextAddedSubtitle, let last = newSubs.last {
            selectNextAddedSubtitle = false
            subtitleTracks = newSubs
            applySubtitleTrack(last.id)
        }
        if newSubs != subtitleTracks { subtitleTracks = newSubs }
        syncSelection()
        loadChapters()

        // VLC switches a subtitle track on whenever a default-flagged stream appears, which can be after
        // the first tracks load. Until the viewer chooses, keep enforcing "off by default" (forced tracks excepted).
        if !userChoseSubtitle, !options.subtitlesOnByDefault, let current = currentSubtitleTrack,
           !subtitleTracks.contains(where: { $0.id == current && $0.isForced }) {
            applySubtitleTrack(nil)
        }
        tracksLoaded = !audioTracks.isEmpty
    }

    private func syncSelection() {
        let a = vlcAudioTracks.firstIndex(where: \.isSelected), t = vlcSubtitleTracks.firstIndex(where: \.isSelected)
        if a != currentAudioTrack { currentAudioTrack = a }
        if t != currentSubtitleTrack { currentSubtitleTrack = t }
    }

    private func loadChapters() {
        let descs = player.chapterDescriptions(ofTitle: player.currentTitleIndex)
        let newChapters = descs.enumerated().map { i, d in
            Chapter(id: i, title: d.name ?? "Chapter \(i + 1)", start: TimeInterval(d.timeOffset.intValue) / 1000, duration: TimeInterval(d.durationTime.intValue) / 1000)
        }
        if newChapters != chapters { chapters = newChapters }
    }

    static func channelLabel(_ n: Int) -> String { switch n { case 1: "mono"; case 2: "2.0"; case 6: "5.1"; case 8: "7.1"; default: "\(n)ch" } }

    /// "Track 1 - [English]" → "English"
    private static func language(in name: String) -> String? {
        guard let open = name.lastIndex(of: "["), let close = name.lastIndex(of: "]"), open < close else { return nil }
        return String(name[name.index(after: open)..<close])
    }
}

#if canImport(UIKit)
typealias PlatformView = UIView
#else
import AppKit
typealias PlatformView = NSView
#endif
#endif

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
