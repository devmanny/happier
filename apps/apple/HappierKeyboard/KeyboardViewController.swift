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

    override func viewDidLoad() {
        super.viewDidLoad()
        // The system gives a keyboard its width: the screen's, or a narrow one while it floats on an iPad.
        // Its height is ours to say, and the system only hears it through content held to all four edges.
        // Set on `view` alone it's ignored, `allowsSelfSizing` or not: the keyboard keeps the height of
        // the one shown before it, giant or squashed (measured on an iPad, docked and floating).
        let host = UIHostingController(rootView: KeyboardView(model: model))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        view.clipsToBounds = true
        // Under the system's own, which say otherwise while the keyboard comes in.
        let height = host.view.heightAnchor.constraint(equalToConstant: KeyboardView.height)
        height.priority = .required - 1
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            height,
        ])
        host.didMove(toParent: self)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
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
