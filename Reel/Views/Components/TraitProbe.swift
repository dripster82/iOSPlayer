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
            guard logged < 60 else { return }
            logged += 1
            // Every changed trait by type, private and custom ones too, which the descriptions omit.
            let types = traitCollection.changedTraits(from: previous).map { String(describing: $0) }.sorted().joined(separator: ", ")
            // The descriptions list every trait, private ones too, as "Name = value" pairs: the
            // pairs on one side only are what changed.
            // (the first pair carries the object's address, which always differs: dropped)
            let pairs = { (t: UITraitCollection?) -> Set<String> in
                let d = (t?.description ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
                return Set(d.components(separatedBy: CharacterSet(charactersIn: ",;")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.hasPrefix("UITraitCollection:") && !$0.isEmpty })
            }
            let before = pairs(previous), after = pairs(traitCollection)
            let changed = after.subtracting(before).sorted().joined(separator: ", ")
            let was = before.subtracting(after).sorted().joined(separator: ", ")
            Diagnostics.log("ui", "trait change \(name) \(logged): " + (changed.isEmpty && was.isEmpty ? "no described trait differs" : "now [\(changed.prefix(300))] was [\(was.prefix(300))]") + "; changed: \(types.prefix(400))")
        }
    }
}
