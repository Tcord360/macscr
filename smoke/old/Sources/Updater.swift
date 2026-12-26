import Cocoa
import Security

/// Checks GitHub Releases for a newer build and replaces this app with it.
/// Settings live in UserDefaults (outside the app bundle), so they are kept.
@MainActor
final class Updater {
    static let shared = Updater()

    private let repo = "Tcord360/macscr"
    private let assetName = "macscr-app.zip"
    private(set) var isBusy = false

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        let tag_name: String
        let name: String?
        let assets: [Asset]
    }

    private struct UpdateError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    }

    var displayVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        return "\(short) (build \(currentBuild))"
    }

    // MARK: Check

    func checkForUpdates() {
        guard !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let release = try await fetchLatestRelease()
                guard let build = Self.buildNumber(fromTag: release.tag_name),
                      let asset = release.assets.first(where: { $0.name == assetName }) else {
                    throw UpdateError("The latest GitHub release doesn't contain a macscr app.")
                }
                guard build > currentBuild else {
                    showAlert("You're up to date", "macscr \(displayVersion) is the newest version.")
                    return
                }
                let title = release.name ?? "build \(build)"
                guard confirm("\(title) is available",
                              "You have \(displayVersion). Update now? macscr will restart and keep your settings.",
                              ok: "Update") else { return }
                try await install(from: asset.browser_download_url, expectedBuild: build)
            } catch {
                showAlert("Couldn't update macscr", error.localizedDescription)
            }
        }
    }

    private func fetchLatestRelease() async throws -> Release {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("macscr-updater", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { throw UpdateError("No releases have been published on GitHub yet.") }
        guard status == 200 else { throw UpdateError("GitHub answered with status \(status). Try again later.") }
        return try JSONDecoder().decode(Release.self, from: data)
    }

    /// Tags look like "build-42".
    private static func buildNumber(fromTag tag: String) -> Int? {
        tag.split(separator: "-").last.flatMap { Int($0) }
    }

    // MARK: Install

    private func install(from url: URL, expectedBuild: Int) async throws {
        let fm = FileManager.default
        let currentApp = Bundle.main.bundleURL
        let parent = currentApp.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parent.path) else {
            throw UpdateError("macscr can't write to \(parent.path). Move macscr.app to your Applications folder and try again.")
        }

        let (downloaded, response) = try await URLSession.shared.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UpdateError("The download failed. Try again later.")
        }

        let work = fm.temporaryDirectory.appendingPathComponent("macscr-update-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let zip = work.appendingPathComponent("update.zip")
        try fm.moveItem(at: downloaded, to: zip)
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path])

        let newApp = work.appendingPathComponent("macscr.app")
        guard let info = Bundle(url: newApp)?.infoDictionary,
              info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier else {
            throw UpdateError("The downloaded file isn't a macscr app.")
        }
        guard Int(info["CFBundleVersion"] as? String ?? "") == expectedBuild else {
            throw UpdateError("The downloaded app has an unexpected version.")
        }
        try verifySignature(of: newApp)

        // A helper waits for macscr to quit, swaps the app, and reopens it.
        let script = """
        while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done
        /bin/rm -rf "$2.old"
        if /bin/mv "$2" "$2.old" && /bin/mv "$3" "$2"; then
          /bin/rm -rf "$2.old"
        else
          [ -d "$2" ] || /bin/mv "$2.old" "$2"
        fi
        /usr/bin/xattr -dr com.apple.quarantine "$2" 2>/dev/null
        /usr/bin/open "$2" --args --updated
        /bin/rm -rf "$4"
        """
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", script, "sh",
                            String(ProcessInfo.processInfo.processIdentifier),
                            currentApp.path, newApp.path, work.path]
        try helper.run()
        NSApp.terminate(nil)
    }

    private func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw UpdateError("Unpacking the update failed.")
        }
    }

    /// The new app must be validly signed, and signed the same way as this app
    /// when this app is signed with the release certificate.
    private func verifySignature(of app: URL) throws {
        var newCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &newCode) == errSecSuccess, let newCode else {
            throw UpdateError("Couldn't read the update's signature.")
        }

        var selfCode: SecCode?
        var selfStatic: SecStaticCode?
        var requirement: SecRequirement?
        if SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
           SecCodeCopyStaticCode(selfCode, [], &selfStatic) == errSecSuccess, let selfStatic,
           !Self.isAdHoc(selfStatic),
           SecCodeCopyDesignatedRequirement(selfStatic, [], &requirement) == errSecSuccess {
            // Signed with a certificate: the update must match it.
        } else {
            requirement = nil   // ad-hoc build: only check the update is intact
        }

        guard SecStaticCodeCheckValidity(newCode, [], requirement) == errSecSuccess else {
            throw UpdateError("The update's signature doesn't match this app, so it wasn't installed.")
        }
    }

    private static func isAdHoc(_ code: SecStaticCode) -> Bool {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let flags = dict[kSecCodeInfoFlags as String] as? UInt32 else { return true }
        return flags & SecCodeSignatureFlags.adhoc.rawValue != 0
    }

    // MARK: Alerts

    private func showAlert(_ title: String, _ text: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    private func confirm(_ title: String, _ text: String, ok: String) -> Bool {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: ok)
        alert.addButton(withTitle: "Later")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
