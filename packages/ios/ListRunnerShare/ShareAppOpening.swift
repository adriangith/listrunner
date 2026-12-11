import Foundation
import UIKit

/// Opens ListRunner on a destination list from the share sheet, so the
/// person who just tapped Add lands on the list instead of switching
/// apps by hand.
///
/// Why this exists (11 December 2026): Apple provides no supported API
/// for a share extension to open its containing app.
/// `NSExtensionContext.open(_:completionHandler:)` is documented for
/// Today and iMessage extensions only ("Each extension point determines
/// whether to support this method"; the App Extension Programming Guide
/// states a Today widget — "and no other app extension type" — can ask
/// to open its containing app). No newer supported route was found in
/// the iOS 27 SDK or docs.
///
/// What it does: walks the responder chain from the extension's view
/// hierarchy to the host process's `UIApplication` and calls the public
/// `open(_:options:completionHandler:)` with the app's own
/// `listrunner://lists/<destination>` URL. Only public API is used — no
/// private symbols, no selector tricks. (The pre-iOS 18 form,
/// performing the deprecated `openURL:` selector, is refused since
/// iOS 18 and is not used.) The share extension process runs inside the
/// host app, which is why a `UIApplication` is reachable at all.
///
/// Risks, accepted by the user on 11 December 2026:
/// - App Review: this relies on undocumented reachability of the host's
///   `UIApplication` from an extension. Review may flag it; the app is
///   also distributed outside review (personal install), but TestFlight/
///   App Store builds must expect possible questions or rejection.
/// - Future iOS: Apple can break the chain at any release (iOS 18
///   already refused the deprecated selector form). If opening stops
///   working, delete this file and its one call site; the sheet falls
///   back to the "Added to … Open ListRunner to see them." message.
///
/// Guarantees: callers must enqueue the share (atomic JSON file write)
/// BEFORE calling this, so the app can ingest by the time the list is
/// shown. Returns false when no `UIApplication` is found or the URL is
/// malformed; the caller then keeps the fallback message.
enum ShareAppOpening {
    static func openListRunner(destinationListID: UUID, from responder: UIResponder) -> Bool {
        guard let url = URL(string: "listrunner://lists/\(destinationListID.uuidString)") else {
            return false
        }
        var current: UIResponder? = responder
        while let candidate = current {
            if let application = candidate as? UIApplication {
                application.open(url, options: [:], completionHandler: nil)
                return true
            }
            current = candidate.next
        }
        return false
    }
}
