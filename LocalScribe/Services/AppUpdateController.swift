import AppKit
import CryptoKit
import Foundation
import Observation

struct AppUpdateManifest: Codable, Equatable, Sendable {
    let version: String
    let build: String
    var bundleIdentifier: String? = nil
    let downloadURL: URL
    let sha256: String
    let releaseNotes: String?
    let minimumSystemVersion: String?
    let publishedAt: Date?
    let sizeBytes: Int64?

    enum CodingKeys: String, CodingKey {
        case version
        case build
        case bundleIdentifier = "bundle_id"
        case downloadURL = "download_url"
        case sha256
        case releaseNotes = "release_notes"
        case minimumSystemVersion = "minimum_system_version"
        case publishedAt = "published_at"
        case sizeBytes = "size_bytes"
    }
}

enum AppUpdateState: Equatable {
    case idle
    case checking
    case available(AppUpdateManifest)
    case upToDate
    case downloading(Double)
    case ready(AppUpdateManifest)
    case failed(String)
}

typealias UpdateProgressHandler = @Sendable (Double) -> Void
typealias UpdateManifestFetcher = @Sendable (URL) async throws -> AppUpdateManifest

struct UpdateProgressReporter: Sendable {
    let handler: UpdateProgressHandler

    func callAsFunction(_ progress: Double) {
        handler(progress)
    }
}

typealias UpdatePreparer = @Sendable (AppUpdateManifest, UpdateProgressReporter) async throws -> URL

@MainActor
@Observable
final class AppUpdateController {
    static let automaticUpdatesDefaultsKey = "AutomaticUpdatesEnabled"
    static let automaticCheckInterval = Duration.seconds(6 * 60 * 60)

    let manifestURLString: String

    private(set) var state: AppUpdateState = .idle
    private(set) var downloadedAppURL: URL?
    private(set) var automaticUpdatesEnabled: Bool
    private var currentManifest: AppUpdateManifest?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let currentVersion: String
    @ObservationIgnored private let currentBuild: String
    @ObservationIgnored private let manifestFetcher: UpdateManifestFetcher
    @ObservationIgnored private let updatePreparer: UpdatePreparer
    @ObservationIgnored private var automaticUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var installProcess: Process?

    init(
        defaults: UserDefaults = .standard,
        currentVersion: String = AppInfo.version,
        currentBuild: String = AppInfo.build,
        manifestFetcher: UpdateManifestFetcher? = nil,
        updatePreparer: UpdatePreparer? = nil
    ) {
        self.defaults = defaults
        self.currentVersion = currentVersion
        self.currentBuild = currentBuild
        manifestURLString = AppInfo.updateManifestURL.absoluteString
        automaticUpdatesEnabled = defaults.object(forKey: Self.automaticUpdatesDefaultsKey) as? Bool ?? true
        self.manifestFetcher = manifestFetcher ?? { url in
            try await Self.fetchManifest(from: url)
        }
        if let updatePreparer {
            self.updatePreparer = updatePreparer
        } else {
            let preparation = UpdatePreparationActor()
            self.updatePreparer = { manifest, reporter in
                let packageURL = try await Self.downloadPackage(manifest) { reporter($0) }
                return try await preparation.prepare(
                    packageURL: packageURL,
                    manifest: manifest,
                    expectedBundleIdentifier: AppInfo.bundleIdentifier
                )
            }
        }
    }

    var statusText: String {
        switch state {
        case .idle: L10n.text("尚未检查更新")
        case .checking: L10n.text("正在检查更新…")
        case .available(let manifest): L10n.format("发现 %@ (%@)", manifest.version, manifest.build)
        case .upToDate: L10n.text("当前已是最新版本")
        case .downloading(let progress): L10n.format("正在下载 %@", progress.formatted(.percent.precision(.fractionLength(0))))
        case .ready: L10n.text("更新已准备好，重启后替换应用")
        case .failed(let message): message
        }
    }

    var canInstall: Bool {
        if case .ready = state { return downloadedAppURL != nil }
        return false
    }

    func setAutomaticUpdatesEnabled(_ enabled: Bool) {
        guard automaticUpdatesEnabled != enabled else { return }
        automaticUpdatesEnabled = enabled
        defaults.set(enabled, forKey: Self.automaticUpdatesDefaultsKey)
        if enabled {
            startAutomaticUpdates()
        } else {
            stopAutomaticUpdates()
        }
    }

    func startAutomaticUpdates() {
        guard automaticUpdatesEnabled, automaticUpdateTask == nil else { return }
        automaticUpdateTask = Task { [weak self] in
            guard let self else { return }
            await runAutomaticUpdateCycle()
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.automaticCheckInterval)
                } catch {
                    break
                }
                await runAutomaticUpdateCycle()
            }
        }
    }

    func stopAutomaticUpdates() {
        automaticUpdateTask?.cancel()
        automaticUpdateTask = nil
    }

    func runAutomaticUpdateCycle() async {
        guard automaticUpdatesEnabled else { return }
        switch state {
        case .checking, .downloading, .ready:
            return
        case .idle, .available, .upToDate, .failed:
            break
        }
        await checkForUpdates()
        guard !Task.isCancelled, case .available = state else { return }
        await downloadAvailableUpdate()
    }

    func checkForUpdates() async {
        guard let manifestURL = URL(string: manifestURLString) else {
            state = .failed(L10n.text("更新地址无效。"))
            return
        }

        state = .checking
        do {
            let manifest = try await manifestFetcher(manifestURL)
            currentManifest = manifest
            if isNewer(manifest) {
                state = .available(manifest)
            } else {
                state = .upToDate
            }
        } catch is CancellationError {
            state = .idle
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func downloadAvailableUpdate() async {
        let manifest: AppUpdateManifest?
        switch state {
        case .available(let available): manifest = available
        case .ready(let ready): manifest = ready
        default: manifest = currentManifest
        }
        guard let manifest else {
            state = .failed(L10n.text("没有可下载的更新。"))
            return
        }

        state = .downloading(0)
        do {
            let reporter = UpdateProgressReporter { [weak self] progress in
                Task { @MainActor in
                    guard let self, case .downloading = self.state else { return }
                    self.state = .downloading(progress)
                }
            }
            let appURL = try await updatePreparer(manifest, reporter)
            downloadedAppURL = appURL
            state = .ready(manifest)
        } catch is CancellationError {
            state = .idle
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func installAndRelaunch() throws {
        guard let downloadedAppURL else { throw UpdateError.noDownloadedApp }
        // Quitting can take a while; a second click must not start a second installer.
        if installProcess?.isRunning != true {
            let scriptURL = try makeInstallScript()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = [
                scriptURL.path,
                Bundle.main.bundleURL.path,
                downloadedAppURL.path,
                String(ProcessInfo.processInfo.processIdentifier)
            ]
            try process.run()
            installProcess = process
        }
        Self.allowTermination(of: NSApp.windows)
        NSApp.terminate(nil)
    }

    /// By default, AppKit ignores a quit request while any window shows a sheet or alert, such as the
    /// main window's own update prompt when the user installs from Settings.
    static func allowTermination(of windows: [NSWindow]) {
        for window in windows {
            window.attachedSheet?.preventsApplicationTerminationWhenModal = false
        }
    }

    func reset() {
        state = .idle
        downloadedAppURL = nil
        currentManifest = nil
    }

    private func isNewer(_ manifest: AppUpdateManifest) -> Bool {
        if manifest.version.compare(currentVersion, options: .numeric) == .orderedDescending {
            return true
        }
        if manifest.version == currentVersion {
            return manifest.build.compare(currentBuild, options: .numeric) == .orderedDescending
        }
        return false
    }

    private static func fetchManifest(from manifestURL: URL) async throws -> AppUpdateManifest {
        var request = URLRequest(url: manifestURL)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode ?? 200 < 400 else {
            throw UpdateError.invalidResponse
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AppUpdateManifest.self, from: data)
    }

    private static func downloadPackage(
        _ manifest: AppUpdateManifest,
        progress: @escaping UpdateProgressHandler
    ) async throws -> URL {
        let (temporaryURL, response) = try await URLSession.shared.download(from: manifest.downloadURL) { downloadProgress in
            progress(downloadProgress.fractionCompleted)
        }
        guard (response as? HTTPURLResponse)?.statusCode ?? 200 < 400 else {
            throw UpdateError.invalidResponse
        }
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalScribeUpdate-\(UUID().uuidString).zip")
        try FileManager.default.moveItem(at: temporaryURL, to: target)
        return target
    }

    /// Replaces the app only after the running copy has quit. If it never quits, nothing changes.
    /// The app itself gives up waiting for unfinished work after 45 seconds.
    nonisolated static func installScript(exitTimeout: Int = 60) -> String {
        """
        #!/bin/zsh
        set -euo pipefail
        current="$1"
        replacement="$2"
        running="$3"
        backup="${current}.previous"
        while kill -0 "$running" 2>/dev/null; do
          if (( SECONDS >= \(exitTimeout) )); then
            rm -f "$0"
            exit 1
          fi
          sleep 0.2
        done
        rm -rf "$backup"
        if [[ -d "$current" ]]; then
          mv "$current" "$backup"
        fi
        ditto "$replacement" "$current"
        xattr -dr com.apple.FinderInfo "$current" 2>/dev/null || true
        xattr -dr com.apple.ResourceFork "$current" 2>/dev/null || true
        open "$current"
        rm -rf "$backup"
        rm -rf "$(dirname "$replacement")"
        rm -f "$0"
        """
    }

    private func makeInstallScript() throws -> URL {
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("install-localscribe-\(UUID().uuidString).zsh")
        try Self.installScript().write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

}

private actor UpdatePreparationActor {
    func prepare(
        packageURL: URL,
        manifest: AppUpdateManifest,
        expectedBundleIdentifier: String
    ) throws -> URL {
        let actualHash = try sha256Hex(of: packageURL)
        guard actualHash.lowercased() == manifest.sha256.lowercased() else {
            throw UpdateError.checksumMismatch
        }
        let appURL = try extractApp(from: packageURL)
        try validateExtractedApp(
            appURL,
            manifest: manifest,
            expectedBundleIdentifier: expectedBundleIdentifier
        )
        return appURL
    }

    private func extractApp(from packageURL: URL) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalScribeUpdate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", packageURL.path, directory.path]
        let errorPipe = Pipe()
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
            throw UpdateError.extractionFailed(String(data: data, encoding: .utf8) ?? "ditto failed")
        }
        let candidates = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "app" } ?? []
        guard let appURL = candidates.first(where: { $0.lastPathComponent == "声迹.app" }) ?? candidates.first else {
            throw UpdateError.noAppInArchive
        }
        return appURL
    }

    private func validateExtractedApp(
        _ appURL: URL,
        manifest: AppUpdateManifest,
        expectedBundleIdentifier: String
    ) throws {
        if let declaredBundleIdentifier = manifest.bundleIdentifier,
           declaredBundleIdentifier != expectedBundleIdentifier {
            throw UpdateError.invalidBundle
        }
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let bundle = Bundle(url: appURL),
              bundle.bundleIdentifier == expectedBundleIdentifier,
              FileManager.default.fileExists(atPath: infoURL.path) else {
            throw UpdateError.invalidBundle
        }
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        guard version == manifest.version, build == manifest.build else {
            throw UpdateError.versionMismatch
        }
        try verifyCodeSignature(appURL)
    }

    private func verifyCodeSignature(_ appURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--verify", "--deep", "--strict", "--verbose=2", appURL.path]
        let errorPipe = Pipe()
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "codesign failed"
            throw UpdateError.invalidCodeSignature(message)
        }
    }

    private func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let data = handle.readData(ofLength: 4 * 1_024 * 1_024)
            guard !data.isEmpty else { return false }
            hasher.update(data: data)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private enum UpdateError: LocalizedError {
    case invalidResponse
    case checksumMismatch
    case extractionFailed(String)
    case noAppInArchive
    case invalidBundle
    case versionMismatch
    case invalidCodeSignature(String)
    case noDownloadedApp

    var errorDescription: String? {
        switch self {
        case .invalidResponse: L10n.text("更新服务器返回了无效响应。")
        case .checksumMismatch: L10n.text("更新包校验失败，已停止安装。")
        case .extractionFailed(let message): L10n.format("更新包解压失败：%@", message)
        case .noAppInArchive: L10n.text("更新包中没有找到 .app。")
        case .invalidBundle: L10n.text("更新包不是声迹应用。")
        case .versionMismatch: L10n.text("更新包版本与更新说明不一致。")
        case .invalidCodeSignature(let message): L10n.format("更新包签名验证失败：%@", message)
        case .noDownloadedApp: L10n.text("尚未准备好可安装的更新。")
        }
    }
}

private extension URLSession {
    func download(
        from url: URL,
        progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> (URL, URLResponse) {
        let delegate = DownloadProgressDelegate(progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await session.download(from: url)
    }
}

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progressHandler: @Sendable (Progress) -> Void

    init(progress: @escaping @Sendable (Progress) -> Void) {
        progressHandler = progress
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = Progress(totalUnitCount: totalBytesExpectedToWrite)
        progress.completedUnitCount = totalBytesWritten
        progressHandler(progress)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {}
}
