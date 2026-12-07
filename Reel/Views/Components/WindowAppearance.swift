import SwiftUI
import UIKit

/// The app's light or dark theme, set once on the window instead of through SwiftUI's
/// `preferredColorScheme`. That modifier is a preference: after every render the hosting view
/// re-applied it from `Update.dispatchActions`, and on a launch after a restart each application
/// walked the traits of every UIKit view under the window (`-[UIView _wrappedProcessTraitChanges:]`)
/// for 20–30 s of main thread, with no trait actually changing (HANDOVER, 7 Dec 2026).
/// The window's own override reaches sheets and covers too, and costs one pass when it changes.
struct WindowAppearance: UIViewRepresentable {
    let scheme: ColorScheme?

    func makeUIView(context: Context) -> Holder { Holder() }
    func updateUIView(_ view: Holder, context: Context) {
        view.style = switch scheme { case .dark: .dark; case .light: .light; default: .unspecified }
    }

    final class Holder: UIView {
        var style: UIUserInterfaceStyle = .unspecified { didSet { apply() } }
        override func didMoveToWindow() { super.didMoveToWindow(); apply() }
        private func apply() {
            guard let window, window.overrideUserInterfaceStyle != style else { return }
            window.overrideUserInterfaceStyle = style
        }
    }
}
