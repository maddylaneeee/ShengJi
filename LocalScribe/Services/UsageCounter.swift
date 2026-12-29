import CryptoKit
import Foundation
import IOKit
import Observation

/// Counts how many Macs use LocalScribe: once per calendar month, sends one anonymous ID and nothing else.
///
/// The ID is a one-way hash of the hardware UUID, so the server can recognize a Mac it has already
/// counted without learning the UUID. The command line, Debug builds, and tests never send it.
@MainActor
@Observable
final class UsageCounter {
    static let enabledDefaultsKey = "AnonymousCountEnabled"
    static let countedMonthDefaultsKey = "AnonymousCountMonth"
    static let checkInterval = Duration.seconds(6 * 60 * 60)

#if DEBUG
    static let shared = UsageCounter(isAllowed: false)
#else
    static let shared = UsageCounter(isAllowed: true)
#endif

    private(set) var isEnabled: Bool
    @ObservationIgnored private let isAllowed: Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let endpoint: URL
    @ObservationIgnored private let hardwareUUID: () -> String?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var task: Task<Void, Never>?

    init(
        isAllowed: Bool,
        defaults: UserDefaults = .standard,
        endpoint: URL = AppInfo.usageCountURL,
        hardwareUUID: @escaping () -> String? = UsageCounter.readHardwareUUID,
        now: @escaping () -> Date = { Date() }
    ) {
        self.isAllowed = isAllowed
        self.defaults = defaults
        self.endpoint = endpoint
        self.hardwareUUID = hardwareUUID
        self.now = now
        isEnabled = defaults.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledDefaultsKey)
        if enabled {
            start()
        } else {
            task?.cancel()
            task = nil
        }
    }

    /// Sends in the background now, then checks every six hours for a retry or a new month.
    func start() {
        guard isAllowed, isEnabled, task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.countIfNeeded()
                do {
                    try await Task.sleep(for: Self.checkInterval)
                } catch {
                    return
                }
            }
        }
    }

    func countIfNeeded() async {
        guard isAllowed, isEnabled else { return }
        let month = Self.month(of: now())
        guard defaults.string(forKey: Self.countedMonthDefaultsKey) != month,
              let uuid = hardwareUUID(), !uuid.isEmpty else { return }
        // Failures stay silent; the next check retries.
        guard await Self.send(Self.anonymousID(hardwareUUID: uuid), to: endpoint) else { return }
        defaults.set(month, forKey: Self.countedMonthDefaultsKey)
    }

    nonisolated static func anonymousID(hardwareUUID: String) -> String {
        SHA256.hash(data: Data("ca.lixinchen.localscribe/count/v1:\(hardwareUUID.uppercased())".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    nonisolated static func month(of date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let parts = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }

    nonisolated static func readHardwareUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }

    private nonisolated static func send(_ identifier: String, to endpoint: URL) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        // The defaults would reveal the app build, the macOS version, and the user's languages.
        configuration.httpAdditionalHeaders = ["User-Agent": "LocalScribe", "Accept-Language": "en"]
        let session = URLSession(configuration: configuration, delegate: RedirectBlocker(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"id":"\#(identifier)"}"#.utf8)
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 204
    }
}

private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
