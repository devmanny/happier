import HappierKit
import os
import SwiftUI
import UIKit

private let log = Logger(subsystem: "dev.happier.apple", category: "keyboard")

/// The dictation keyboard: your words appear in the text field as they're heard, or you tell the AI
/// what message to write and what to change in it, and the keys you still need (globe, space, delete,
/// return). The app does the listening (`DictationKeyboard`); this types what it publishes.
final class KeyboardViewController: UIInputViewController {
    private lazy var model = KeyboardModel(controller: self)

    /// The keyboard's height, the one size a keyboard has a say in. Under the system's own
    /// constraints, which win while it animates in or floats.
    private lazy var height: NSLayoutConstraint = {
        let height = view.heightAnchor.constraint(equalToConstant: KeyboardView.height)
        height.priority = .required - 1
        return height
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        // The system gives a keyboard its width: the screen's, or a narrow one while it floats on an
        // iPad. What's inside only fills it, by its frame. Held by constraints, the content's own
        // size counted too: one laid out for the full width kept the floating keyboard from narrowing.
        let host = UIHostingController(rootView: KeyboardView(model: model))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addChild(host)
        view.addSubview(host.view)
        view.clipsToBounds = true
        host.didMove(toParent: self)
        // An iPhone gives a keyboard the height of its own, taller, unless it sizes itself: an empty strip
        // on top. Not on an iPad: sizing itself, the floating one spilled over.
        if UIDevice.current.userInterfaceIdiom == .phone {
            (view as? UIInputView)?.allowsSelfSizing = true
            height.isActive = true
        }
    }

    override func updateViewConstraints() {
        super.updateViewConstraints()
        // Once the keyboard is on its way in: before, the view still has the size it was made with.
        if appearing, !height.isActive { height.isActive = true }
    }

    private var appearing = false

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        appearing = true
        view.setNeedsUpdateConstraints()
        model.appeared()
    }

    /// The system's own globe comes and goes (docked or floating on an iPad, an iPhone app on an
    /// iPad): whether the keyboard shows one is asked again on every layout, as Apple recommends.
    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        model.laidOut(width: view.bounds.width, needsGlobe: needsInputModeSwitchKey)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        model.disappeared()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        model.fieldChanged()
        model.checkMessageSent()
        model.textChanged()
    }

    /// Opens the app. A keyboard has no `UIApplication.shared`; the app object is reached through
    /// the responder chain, as every keyboard that opens its app does. False when it isn't there.
    func openApp(_ url: URL) -> Bool {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication, application.responds(to: selector) {
                typealias Open = @convention(c) (NSObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                let open = unsafeBitCast(application.method(for: selector), to: Open.self)
                open(application, selector, url as NSURL, NSDictionary(), nil)
                log.notice("opened the app")
                return true
            }
            responder = current.next
        }
        log.error("couldn't open the app: no application in the responder chain")
        return false
    }
}
