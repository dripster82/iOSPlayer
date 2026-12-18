import SwiftUI
import MediaCore
import Library
import Metadata

/// Poster + title + subtitle. Badges: unwatched count, low-confidence "?", watched tick, favourite heart, progress bar.
struct PosterCard: View {
    @EnvironmentObject private var library: LibraryStore
    let item: MediaItem
    var subtitle: String? = nil
    var wide = false
    /// Lines the subtitle may use, all reserved, so every card in a row has the same height (a lazy
    /// row sizes itself from its first cards and squeezed a taller one's picture).
    var subtitleLines = 1

    var body: some View {
        let _ = Diagnostics.count("poster card body")
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topTrailing) {
                ArtworkImage(url: wide ? (ArtworkURL.still(item.stillPath) ?? item.backdropURL(size: .small) ?? item.posterURL) : item.posterURL, title: item.title, aspect: wide ? 16 / 9 : 2 / 3)
                    .overlay(alignment: .bottom) {
                        if let p = progress {
                            GeometryReader { g in
                                Rectangle().fill(.black.opacity(0.45)).frame(height: 4)
                                    .overlay(alignment: .leading) { Rectangle().fill(Color.accentColor).frame(width: g.size.width * p, height: 4) }
                            }.frame(height: 4)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if watched { Image(systemName: "checkmark").font(.caption2.bold()).foregroundStyle(.black).padding(4).background(.green, in: Circle()).padding(6) }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if library.isFavourite(item.itemKey) { Image(systemName: "heart.fill").font(.footnote).foregroundStyle(Color.accentColor).shadow(radius: 3).padding(6) }
                    }
                if let badge {
                    Text(badge.text).font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(badge.low ? Color.yellow : Color.accentColor, in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(.black).padding(6)
                }
            }
            Text(item.kind == .episode ? (item.show?.title ?? item.title) : item.title).font(.footnote.weight(.semibold)).lineLimit(1)
            Text(subtitle ?? defaultSubtitle).font(.caption).foregroundStyle(.secondary)
                .lineLimit(subtitleLines, reservesSpace: subtitleLines > 1)
        }
        .contentShape(Rectangle())
    }

    private var defaultSubtitle: String {
        switch item.kind {
        case .show: item.seasonsLabel
        case .film: [item.year.map(String.init), library.preferredFile(item)?.resolution].compactMap { $0 }.joined(separator: " · ")
        case .episode: item.show?.kind == .audiobook ? "Part \(item.episodeNumber ?? 0)" : [item.episodeCode, item.title].compactMap { $0 }.joined(separator: " · ")
        case .audiobook: item.author ?? ""
        }
    }

    private var progress: Double? {
        guard item.kind != .show, let ws = library.watchState(item.itemKey), ws.isInProgress else { return nil }
        return ws.progress
    }
    private var watched: Bool { item.kind != .show && library.watchState(item.itemKey)?.watched == true }
    private var badge: (text: String, low: Bool)? {
        if item.kind == .show { let n = library.unwatchedCount(item); return n > 0 ? ("\(n)", false) : nil }
        if item.confidence == .autoLow || item.confidence == .unmatched { return ("?", true) }
        if item.kind != .episode, item.addedAt > Date().addingTimeInterval(-7 * 86400), library.watchState(item.itemKey)?.watched != true { return ("New", false) }
        return nil
    }
}

/// The actions a long press on a poster offers: one dialog per shelf or grid, anchored to the
/// pressed card. Per card there is only a geometry observer: a `.contextMenu`, a
/// `.confirmationDialog` or even a plain `LongPressGesture` on every card is a UIKit object per
/// card at launch, and creating them held the main thread for 15–30 s after a reboot (HANDOVER,
/// 17 Nov 2026). The press itself comes from `LongPressRelay`, one recogniser on the window.
struct ItemActionsDialog: ViewModifier {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var relay = LongPressRelay.shared
    let items: [MediaItem]
    @Binding var fixMatchTarget: MediaItem?
    /// In the Continue Watching row the destructive action is leaving that row, not hiding the
    /// title from the library: a long press there is about the list, not the film or show.
    var inContinueWatching = false
    /// The pressed item stays set after the dialog closes, so its title and actions do not change
    /// under a closing popover; `presented` alone opens and closes it.
    @State private var item: MediaItem?
    @State private var presented = false
    @State private var artworkTarget: MediaItem?
    @State private var handled: UUID?
    /// The pressed card's rectangle in the shelf's space, where the dialog's popover points.
    @State private var anchor = CGRect.zero
    @State private var frames = CardFrames()

    func body(content: Content) -> some View {
        content
            .environment(\.cardFrames, frames)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frames.shelf = $0 }
            .overlay {
                // An invisible stand-in over the pressed card is the dialog's source. `position`, not
                // `offset`: an offset moves only the drawing, and the popover then pointed at the
                // shelf's first card whichever was pressed.
                Color.clear
                    .frame(width: max(anchor.width, 1), height: max(anchor.height, 1))
                    .confirmationDialog(item.map(dialogTitle) ?? "", isPresented: $presented, titleVisibility: .visible, presenting: item) { item in
                        actions(for: item)
                    }
                    .position(x: anchor.midX, y: anchor.midY)
                    .allowsHitTesting(false)
            }
            .onChange(of: relay.press?.id) { _, id in
                guard let press = relay.press, id != handled else { return }
                handled = id
                // Global points throughout (the root view's space, sidebar included):
                // the press must be inside this shelf's visible frame and on one of its cards.
                let shelf = frames.shelf
                guard shelf.contains(press.point),
                      let hit = frames.cards.first(where: { $0.value.contains(press.point) }),
                      let pressed = items.first(where: { $0.itemKey == hit.key }) else { return }
                Diagnostics.log("ui", "long press: actions for \(pressed.title) at \(Int(press.point.x)),\(Int(press.point.y))\(presented ? " (a stale dialog flag was set)" : "")")
                anchor = hit.value.offsetBy(dx: -shelf.minX, dy: -shelf.minY)
                // The relay fires only while nothing is presented, so a flag still set here is stale
                // (a presentation SwiftUI dropped): clear it and present on the next pass, or the
                // dialog never opens again.
                if presented {
                    presented = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(50))
                        item = pressed; presented = true
                    }
                } else {
                    item = pressed; presented = true
                }
            }
            .sheet(item: $artworkTarget) { ArtworkPickerView(target: .item($0)) }
    }

    /// An episode is named with its show ("Archer: The Rock"): the episode title alone does not say
    /// which series a Continue Watching or Next Up card belongs to.
    private func dialogTitle(_ item: MediaItem) -> String {
        guard item.kind == .episode, let show = item.show?.title, !show.isEmpty else { return item.title }
        return "\(show): \(item.title)"
    }

    @ViewBuilder private func actions(for item: MediaItem) -> some View {
        Button { library.toggleFavourite(item.itemKey) } label: {
            Label(library.isFavourite(item.itemKey) ? "Remove from Favourites" : "Add to Favourites", systemImage: library.isFavourite(item.itemKey) ? "heart.slash" : "heart")
        }
        if item.kind != .show {
            let state = library.watchState(item.itemKey)
            let watched = state?.watched == true
            Button { library.setWatched(!watched, itemKey: item.itemKey) } label: { Label(watched ? "Mark as unwatched" : "Mark as watched", systemImage: watched ? "eye.slash" : "checkmark.circle") }
            if state?.isInProgress == true, !inContinueWatching {
                Button { library.clearProgress(itemKey: item.itemKey) } label: { Label("Remove from Continue Watching", systemImage: "xmark.circle") }
            }
        } else {
            Button { item.episodes.forEach { library.setWatched(true, itemKey: $0.itemKey) } } label: { Label("Mark all watched", systemImage: "checkmark.circle") }
        }
        if settings.tmdb != nil {
            Button { fixMatchTarget = item } label: { Label("Fix match", systemImage: "wrench.and.screwdriver") }
        }
        // A dialog has no submenus: one line per collection.
        if item.kind != .episode {
            ForEach(library.collections(), id: \.id) { c in
                let member = c.itemKeys.contains(item.itemKey)
                Button { library.toggle(item.itemKey, in: c) } label: { Label(member ? "Remove from “\(c.name)”" : "Add to “\(c.name)”", systemImage: member ? "checkmark" : "rectangle.stack") }
            }
        }
        if item.kind != .episode, settings.tmdb != nil {
            Button { artworkTarget = item } label: { Label("Edit artwork…", systemImage: "photo.on.rectangle") }
        }
        if inContinueWatching {
            Button(role: .destructive) { library.clearProgress(itemKey: item.itemKey) } label: { Label("Remove from Continue Watching", systemImage: "xmark.circle") }
        } else {
            Button(role: .destructive) { try? library.hide(item) } label: { Label("Hide from library", systemImage: "eye.slash") }
        }
    }
}

/// Where a shelf and each of its cards are in the window, kept current by `onGeometryChange`, which
/// runs whenever a view's frame changes, scrolling and rows moving included. A `GeometryProxy` read
/// for the same purpose (in the press handler, then in a `GeometryReader` body) kept positions from
/// before Home scrolled or its banners pushed the rows down: on 18 Dec 2026 presses landed against
/// shelves up to 100 points from where they were, opening nothing or another title. Not observable,
/// so scrolling redraws nothing; it is read only when a press comes.
final class CardFrames {
    var shelf = CGRect.zero
    var cards: [String: CGRect] = [:]
}

private struct CardFramesKey: EnvironmentKey { static let defaultValue: CardFrames? = nil }
extension EnvironmentValues {
    var cardFrames: CardFrames? {
        get { self[CardFramesKey.self] }
        set { self[CardFramesKey.self] = newValue }
    }
}

/// Reports a card's frame to its shelf's `itemActionsDialog`; adds nothing UIKit-backed.
private struct ItemCard: ViewModifier {
    @Environment(\.cardFrames) private var frames
    let key: String
    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frames?.cards[key] = $0 }
            .onDisappear { frames?.cards[key] = nil }
    }
}

extension View {
    /// The shelf's or grid's one dialog of item actions for `items`, opened by a long press on a card.
    func itemActionsDialog(items: [MediaItem], fixMatchTarget: Binding<MediaItem?>, inContinueWatching: Bool = false) -> some View {
        modifier(ItemActionsDialog(items: items, fixMatchTarget: fixMatchTarget, inContinueWatching: inContinueWatching))
    }
    /// Lets a long press on this card open its shelf's actions.
    func itemCard(_ item: MediaItem) -> some View { modifier(ItemCard(key: item.itemKey)) }
}
