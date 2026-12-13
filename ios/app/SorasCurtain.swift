// The black screen. The iPhone has to stay on and unlocked while the Mac uses it, so when nobody touches it
// everything turns black: on an OLED screen that is as good as off. A touch brings the app back.

import UIKit

final class SorasCurtain: NSObject {
    private var window: UIWindow?
    private var touched = Date()
    private weak var watched: UIWindow?
    private let wait: TimeInterval = 20

    private final class Black: UIViewController {
        var onTouch: () -> Void = {}
        override func viewDidLoad() { view.backgroundColor = .black }
        override var prefersStatusBarHidden: Bool { true }
        override var prefersHomeIndicatorAutoHidden: Bool { true }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { onTouch() }
    }

    /// Notices every touch on the app and takes none of them
    private final class Watcher: UIGestureRecognizer {
        var onTouch: () -> Void = {}
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { onTouch(); state = .failed }
    }

    /// Once a second, main thread. linked: the Mac is there.
    func tick(linked: Bool) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let main = scene.windows.first(where: { $0 !== window && $0.windowLevel == .normal }) else { return }
        if watched !== main {
            watched = main
            let w = Watcher()
            w.onTouch = { [weak self] in self?.touched = Date() }
            w.cancelsTouchesInView = false
            main.addGestureRecognizer(w)
        }
        // (a question on the screen, such as the pairing PIN, stays visible)
        var asks = false
        var top = main.rootViewController
        while let next = top?.presentedViewController { asks = asks || next is UIAlertController; top = next }
        if !linked || asks || scene.activationState != .foregroundActive { touched = Date(); return lift() }
        if window == nil, Date().timeIntervalSince(touched) > wait { drop(scene) }
    }

    private func drop(_ scene: UIWindowScene) {
        let black = Black()
        black.onTouch = { [weak self] in self?.touched = Date(); self?.lift() }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .statusBar + 1
        w.rootViewController = black
        w.isHidden = false
        window = w
        sorasLog("Soras: screen black")
    }

    private func lift() {
        guard let w = window else { return }
        w.isHidden = true
        window = nil
        sorasLog("Soras: screen back")
    }
}
