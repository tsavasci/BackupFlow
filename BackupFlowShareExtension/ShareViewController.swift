import SwiftUI
import UIKit
import UniformTypeIdentifiers

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.055, green: 0.063, blue: 0.075, alpha: 1.0)

        let providers = extractProviders()
        let rootView = ShareExtensionView(
            providers: providers,
            onOpenMainApp: { [weak self] url in
                self?.openMainApp(url: url)
            },
            onFinish: { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            },
            onCancel: { [weak self] in
                let err = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
                self?.extensionContext?.cancelRequest(withError: err)
            }
        )

        let hosting = UIHostingController(rootView: rootView)
        hosting.view.backgroundColor = .clear
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        hosting.didMove(toParent: self)
    }

    private func extractProviders() -> [NSItemProvider] {
        guard let extensionItems = extensionContext?.inputItems as? [NSExtensionItem] else {
            return []
        }
        return extensionItems.compactMap(\.attachments).flatMap { $0 }
    }

    @discardableResult
    private func openMainApp(url: URL) -> Bool {
        // Walk UIResponder chain to invoke UIApplication.open(_:options:completionHandler:) safely in Share Extension
        var responder: UIResponder? = self
        let openSelector = NSSelectorFromString("openURL:")
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:], completionHandler: nil)
                return true
            }
            if current.responds(to: openSelector) {
                _ = current.perform(openSelector, with: url)
                return true
            }
            responder = current.next
        }
        return false
    }
}
