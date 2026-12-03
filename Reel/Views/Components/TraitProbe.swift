import SwiftUI
import UIKit
import MediaCore

/// Counts the trait changes that reach one point in the view hierarchy and names the traits of the
/// first few. The launch stall after a restart (HANDOVER, "White screen at launch") is UIKit
/// propagating trait changes under the hosting view with no Reel body run; whether that is one
/// change walked slowly or the same change arriving hundreds of times, and which trait, is what
/// this answers. The count shows in the stall line as "trait change <name> ×N".
struct TraitProbe: UIViewRepresentable {
    let name: String
    func makeUIView(context: Context) -> ProbeView { ProbeView(name: name) }
    func updateUIView(_ uiView: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        private let name: String
        private var logged = 0
        init(name: String) { self.name = name; super.init(frame: .zero); isUserInteractionEnabled = false }
        required init?(coder: NSCoder) { fatalError() }

        override func traitCollectionDidChange(_ previous: UITraitCollection?) {
            super.traitCollectionDidChange(previous)
            Diagnostics.count("trait change \(name)")
            guard logged < 16 else { return }
            logged += 1
            // The descriptions list every trait, private ones too, as "Name = value" pairs: the
            // pairs on one side only are what changed.
            let pairs = { (t: UITraitCollection?) in Set((t?.description ?? "").components(separatedBy: ", ")) }
            let before = pairs(previous), after = pairs(traitCollection)
            let changed = after.subtracting(before).sorted().joined(separator: "; ")
            let was = before.subtracting(after).sorted().joined(separator: "; ")
            Diagnostics.log("ui", "trait change \(name) \(logged): now [\(changed.prefix(400))] was [\(was.prefix(400))]")
        }
    }
}
