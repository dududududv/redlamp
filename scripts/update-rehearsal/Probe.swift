import AppKit
import CryptoKit
import Sparkle

/// Disposable local feed. Private material exists only for this interactive signer process.
private func signFixtures() throws {
    let key = Curve25519.Signing.PrivateKey()
    print(key.publicKey.rawRepresentation.base64EncodedString())
    fflush(stdout)
    while let path = readLine() {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let signature = try key.signature(for: data)
        print(signature.base64EncodedString())
        fflush(stdout)
    }
}

@main
@MainActor
final class UpdateProbe: NSObject, NSApplicationDelegate, SPUUpdaterDelegate {
    private var updates: Updates?
    private var done = false
    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    static func main() throws {
        if CommandLine.arguments.contains("--sign-fixtures") {
            try signFixtures()
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let probe = UpdateProbe()
        app.delegate = probe
        withExtendedLifetime(probe) { app.run() }
    }

    private func finish(_ result: String) {
        guard !done else { return }
        done = true
        print("PROBE \(build) \(result)")
        fflush(stdout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
    }

    func applicationDidFinishLaunching(_: Notification) {
        guard Bundle.main.bundleIdentifier?.hasPrefix("app.redlamp.qa.updates.") == true,
              let url = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              URL(string: url)?.host == "127.0.0.1" else { return finish("invalid-test-configuration") }
        guard CommandLine.arguments.contains("--check") else { return finish("boot") }
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "SUHasLaunchedBefore")
        defaults.set(true, forKey: "SUEnableAutomaticChecks")
        defaults.set(true, forKey: "SUAutomaticallyUpdate")
        defaults.set(Date.distantPast, forKey: "SULastCheckTime")
        updates = Updates(delegate: self)
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { self.finish("timeout") }
    }

    func updater(_: SPUUpdater, didAbortWithError error: any Error) {
        let ns = error as NSError
        var current: NSError? = ns
        while let failure = current {
            print("CAUSE \(failure.domain) \(failure.code) \(failure.localizedDescription)")
            current = failure.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        finish("abort \(ns.domain) \(ns.code)")
    }

    func updater(
        _: SPUUpdater,
        willInstallUpdateOnQuit _: SUAppcastItem,
        immediateInstallationBlock _: @escaping () -> Void,
    ) -> Bool {
        finish("staged")
        return true
    }
}
