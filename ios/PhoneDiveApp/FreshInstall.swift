import Foundation
import Security

/// iOS keeps an app's Keychain items after the app is deleted. Without this, a new install starts with the
/// old pairing and the old AI sign-in, and the setup skips steps that no longer work.
enum FreshInstall {
    /// Call before anything reads the Keychain or starts `DiagnosticsLog`.
    static func clearOldSecrets() {
        let files = FileManager.default
        run(documents: files.urls(for: .documentDirectory, in: .userDomainMask)[0],
            support: files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) {
            let pairing = "\(Bundle.main.bundleIdentifier ?? "app.tahakom").pairing"
            // The names of `PairingVaults.services`.
            for service in ["app.tahakom.secrets", pairing, "\(pairing).2"] {
                SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service] as CFDictionary)
            }
        }
    }

    /// Runs `clear` one time on a new install. An update never clears: each version that was opened before
    /// left a log in `documents`, and only deleting the app removes it.
    static func run(documents: URL, support: URL, clear: () -> Void) {
        let files = FileManager.default
        let marker = support.appendingPathComponent("installed")
        guard !files.fileExists(atPath: marker.path) else { return }
        let used = ["phonedive.log", "phonedive.prev.log"].contains {
            files.fileExists(atPath: documents.appendingPathComponent($0).path)
        }
        // Without a saved marker, the next launch would clear again. Keep the items then.
        try? files.createDirectory(at: support, withIntermediateDirectories: true)
        guard files.createFile(atPath: marker.path, contents: nil) else { return }
        if !used { clear() }
    }
}
