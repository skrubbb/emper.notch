import AppKit

/// Release vs test build (Pang 0.1.4). `./scripts/build-app.sh dev` makes "Emper Dev.app" with the bundle id
/// com.skrubbb.emper.dev: its own settings folder (seeded once from the release one), no update checks, and
/// it quits a running release Emper so the two never draw on the same notch. Only the release Emper opens at
/// login (Pang 2026-11-29); quitting Dev opens the release Emper again.
enum AppFlavor {
    static let releaseID = "com.skrubbb.emper"
    static let isDev = Bundle.main.bundleIdentifier == releaseID + ".dev"

    /// Folder name under ~/Library/Application Support.
    static let folder = isDev ? "Emper Dev" : "Emper"

    static func supportURL(_ file: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(folder).appendingPathComponent(file)
    }

    /// Dev only, before settings load: copy the release settings and note once if Dev has none yet.
    static func seedIfNeeded() {
        guard isDev else { return }
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dev = base.appendingPathComponent(folder), rel = base.appendingPathComponent("Emper")
        guard !fm.fileExists(atPath: dev.appendingPathComponent("config.json").path) else { return }
        try? fm.createDirectory(at: dev, withIntermediateDirectories: true)
        for f in ["config.json", "quick-note.txt"] {
            try? fm.copyItem(at: rel.appendingPathComponent(f), to: dev.appendingPathComponent(f))
        }
    }

    /// Dev only: quit a release Emper now and whenever one starts while Dev runs. Watches the running-app list
    /// (the launch notification skips menu-bar-only apps like Emper, measured 2026-11-29).
    private static var watch: NSKeyValueObservation?
    static func keepReleaseClosed() {
        guard isDev else { return }
        let sweep = {
            NSWorkspace.shared.runningApplications
                .filter { $0.bundleIdentifier == releaseID }
                .forEach { $0.terminate() }
        }
        sweep()
        watch = NSWorkspace.shared.observe(\.runningApplications) { _, _ in
            DispatchQueue.main.async { sweep() }
        }
    }

    /// Dev only, on Quit: bring the release Emper back (/Applications/Emper.app, if installed).
    static func reopenRelease() {
        guard isDev else { return }
        watch = nil
        let url = URL(fileURLWithPath: "/Applications/Emper.app")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}
