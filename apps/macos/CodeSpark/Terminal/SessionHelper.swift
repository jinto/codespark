import CryptoKit
import Foundation
import Security

/// Where the program that outlives the app lives, and where it listens.
///
/// It runs from a copy, never from inside the app: an update replaces the app's
/// bundle, and a shell still reads its terminfo and integration from wherever it
/// was started. Copies are named after what is in them, so a new version gets a
/// new one and old shells keep theirs. Old copies stay: they are 3 MB, and
/// deleting the wrong one breaks a running shell.
enum SessionHelper {
    /// The executable to run, or nil when it can't be had — the tab then opens
    /// the ordinary way.
    static func installed(under root: URL) -> URL? {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/CodeSpark Sessions.app")
        guard let identity = codeHash(of: bundled) else {
            NSLog("[CodeSpark] the bundled session holder is missing or not validly signed")
            return nil
        }
        // A copy that no longer matches is stepped over, not repaired: shells may
        // be running from it, and the kernel kills what is written over.
        for attempt in 0..<10 {
            let copy = root.appendingPathComponent(attempt == 0 ? identity : "\(identity)-\(attempt)")
                .appendingPathComponent(bundled.lastPathComponent)
            if !FileManager.default.fileExists(atPath: copy.path) {
                do { try install(bundled, at: copy) } catch {
                    NSLog("[CodeSpark] could not install the session holder at \(copy.path): \(error)")
                    return nil
                }
            }
            if codeHash(of: copy) == identity {
                return copy.appendingPathComponent("Contents/MacOS/codespark-sessions")
            }
        }
        return nil
    }

    private static func install(_ bundled: URL, at copy: URL) throws {
        let files = FileManager.default
        let folder = copy.deletingLastPathComponent()
        let root = folder.deletingLastPathComponent()
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        // Built aside and moved in whole, so a crash never leaves half a copy
        // under a name that says it is complete.
        let partial = root.appendingPathComponent("partial-" + UUID().uuidString)
        defer { try? files.removeItem(at: partial) }
        try files.createDirectory(at: partial, withIntermediateDirectories: true)
        let app = partial.appendingPathComponent(copy.lastPathComponent)
        try files.copyItem(at: bundled, to: app)
        // The user already let the app run, and this came sealed inside it.
        removexattr(app.path, "com.apple.quarantine", 0)
        for case let file as URL in files.enumerator(at: app, includingPropertiesForKeys: nil) ?? .init() {
            removexattr(file.path, "com.apple.quarantine", 0)
        }
        try files.moveItem(at: partial, to: folder)
    }

    /// The signature's hash, which covers every file in the bundle — or nil if
    /// the files no longer match it. Not a team check: a debug build has no team.
    private static func codeHash(of bundle: URL) -> String? {
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, [], &information) == errSecSuccess,
              let hash = (information as? [CFString: Any])?[kSecCodeInfoUnique] as? Data
        else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    /// One directory per store: an app run on a copy of the store must not find
    /// the real one's shells and take them for abandoned. Not in Application
    /// Support, which is too long for a socket's 104 bytes, nor in the temporary
    /// directory, which macOS empties.
    static func socketDirectory(
        forStore store: String,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let hash = SHA256.hash(data: Data(StoreLock.resolved(store).utf8)).prefix(6)
        let directory = home.path + "/.local/state/codespark/" + hash.map { String(format: "%02x", $0) }.joined()
        let longestID = 36
        return directory.utf8.count + 1 + longestID < 104 ? directory : nil
    }
}
