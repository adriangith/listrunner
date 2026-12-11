import Foundation

// The single switch for iCloud sync and list sharing (plan.md, "iCloud sync
// and list sharing"). OFF by default in Release builds until step 7's
// two-account device test passes; Debug and UI-test builds may turn it on.
// Flipping `releaseEnabled` is the only change needed to ship it.
enum SyncFeature {
    static let releaseEnabled = false

    static let preferenceKey = "icloudSyncEnabled.v1"

    // Whether sync may run at all in this build.
    static var available: Bool {
        #if DEBUG
        return true
        #else
        return releaseEnabled
        #endif
    }

    // The user's toggle when the feature is available (default on, per
    // plan.md) and always off when it is not, whatever is stored.
    static func isOn(in defaults: UserDefaults) -> Bool {
        guard available else { return false }
        return defaults.object(forKey: preferenceKey) as? Bool ?? true
    }

    static func setOn(_ on: Bool, in defaults: UserDefaults) {
        defaults.set(on, forKey: preferenceKey)
    }
}
