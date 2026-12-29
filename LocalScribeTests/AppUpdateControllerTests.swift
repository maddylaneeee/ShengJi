import AppKit
import XCTest
@testable import LocalScribe

private actor UpdateClientProbe {
    private(set) var fetchCount = 0
    private(set) var prepareCount = 0

    func fetched() { fetchCount += 1 }
    func prepared() { prepareCount += 1 }
}

@MainActor
final class AppUpdateControllerTests: XCTestCase {
    func testAutomaticCycleChecksAndPreparesNewerUpdate() async {
        let defaults = makeDefaults()
        let probe = UpdateClientProbe()
        let manifest = newerManifest
        let preparedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Prepared-LocalScribe.app", isDirectory: true)
        let controller = AppUpdateController(
            defaults: defaults,
            currentVersion: "1.6.0",
            currentBuild: "23",
            manifestFetcher: { _ in
                await probe.fetched()
                return manifest
            },
            updatePreparer: { received, progress in
                XCTAssertEqual(received, manifest)
                await probe.prepared()
                progress(0.5)
                return preparedURL
            }
        )

        await controller.runAutomaticUpdateCycle()

        XCTAssertEqual(controller.state, .ready(manifest))
        XCTAssertEqual(controller.downloadedAppURL, preparedURL)
        let fetchCount = await probe.fetchCount
        let prepareCount = await probe.prepareCount
        XCTAssertEqual(fetchCount, 1)
        XCTAssertEqual(prepareCount, 1)
    }

    func testDisabledAutomaticCycleDoesNotUseNetwork() async {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppUpdateController.automaticUpdatesDefaultsKey)
        let probe = UpdateClientProbe()
        let manifest = newerManifest
        let controller = AppUpdateController(
            defaults: defaults,
            manifestFetcher: { _ in
                await probe.fetched()
                return manifest
            },
            updatePreparer: { _, _ in
                await probe.prepared()
                return URL(fileURLWithPath: "/tmp/unused.app")
            }
        )

        await controller.runAutomaticUpdateCycle()

        XCTAssertEqual(controller.state, .idle)
        let fetchCount = await probe.fetchCount
        let prepareCount = await probe.prepareCount
        XCTAssertEqual(fetchCount, 0)
        XCTAssertEqual(prepareCount, 0)
    }

    func testOpenSheetDoesNotBlockQuittingForAnUpdate() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: .titled, backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet)
        XCTAssertEqual(window.attachedSheet, sheet)
        XCTAssertTrue(sheet.preventsApplicationTerminationWhenModal)

        AppUpdateController.allowTermination(of: [window])

        XCTAssertFalse(sheet.preventsApplicationTerminationWhenModal)
        window.endSheet(sheet)
        window.close()
    }

    func testInstallerReplacesTheAppOnlyAfterItQuits() async throws {
        let install = try InstallerFixture()
        defer { install.remove() }
        let running = try install.launch("/bin/sleep", ["2"])
        let installer = try install.runInstaller(waitingFor: running)

        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(try install.installedVersion(), "old")

        installer.waitUntilExit()
        XCTAssertFalse(running.isRunning)
        XCTAssertEqual(installer.terminationStatus, 0)
        XCTAssertEqual(try install.installedVersion(), "new")
        XCTAssertTrue(install.didOpenApp)
        XCTAssertFalse(install.hasBackup)
    }

    func testInstallerChangesNothingWhenTheAppKeepsRunning() throws {
        let install = try InstallerFixture()
        defer { install.remove() }
        let running = try install.launch("/bin/sleep", ["30"])
        defer { running.terminate() }

        let installer = try install.runInstaller(waitingFor: running, exitTimeout: 1)
        installer.waitUntilExit()

        XCTAssertNotEqual(installer.terminationStatus, 0)
        XCTAssertEqual(try install.installedVersion(), "old")
        XCTAssertFalse(install.didOpenApp)
    }

    private var newerManifest: AppUpdateManifest {
        AppUpdateManifest(
            version: "9.0.0",
            build: "99",
            downloadURL: URL(string: "https://example.invalid/LocalScribe.zip")!,
            sha256: String(repeating: "a", count: 64),
            releaseNotes: nil,
            minimumSystemVersion: "15.5",
            publishedAt: nil,
            sizeBytes: nil
        )
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "AppUpdateControllerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

/// A fake installed app and update in a temporary folder, with `open` replaced so nothing launches.
private struct InstallerFixture {
    private let root: URL
    private var current: URL { root.appendingPathComponent("Installed/Test.app") }
    private var replacement: URL { root.appendingPathComponent("Update/Test.app") }
    private var openMarker: URL { root.appendingPathComponent("opened") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("InstallerFixture-\(UUID().uuidString)")
        for (app, version) in [(current, "old"), (replacement, "new")] {
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try version.write(to: app.appendingPathComponent("version"), atomically: true, encoding: .utf8)
        }
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let open = bin.appendingPathComponent("open")
        try "#!/bin/sh\ntouch '\(openMarker.path)'\n".write(to: open, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: open.path)
    }

    var didOpenApp: Bool { FileManager.default.fileExists(atPath: openMarker.path) }
    var hasBackup: Bool { FileManager.default.fileExists(atPath: current.path + ".previous") }

    func installedVersion() throws -> String {
        try String(contentsOf: current.appendingPathComponent("version"), encoding: .utf8)
    }

    func launch(_ path: String, _ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ["PATH": root.appendingPathComponent("bin").path + ":/usr/bin:/bin"]
        try process.run()
        return process
    }

    func runInstaller(waitingFor running: Process, exitTimeout: Int = 60) throws -> Process {
        let script = root.appendingPathComponent("install.zsh")
        try AppUpdateController.installScript(exitTimeout: exitTimeout).write(to: script, atomically: true, encoding: .utf8)
        return try launch("/bin/zsh", [script.path, current.path, replacement.path, String(running.processIdentifier)])
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
