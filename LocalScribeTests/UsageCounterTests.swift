import Network
import XCTest
@testable import LocalScribe

@MainActor
final class UsageCounterTests: XCTestCase {
    private let uuid = "01234567-89ab-cdef-0123-456789abcdef"
    private let id = "0263369bff05c7ae6d2cbb3d288bbc832fbb30e2d3637e2de155a2483cbe36fe"

    func testSendsOnlyTheAnonymousIDOncePerMonthAndRetriesFailures() async throws {
        let server = try CountServer(statuses: [503, 204, 302, 204])
        defer { server.stop() }
        let endpoint = try await server.endpoint()
        let defaults = makeDefaults()
        var date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-31T23:59:59Z"))
        let counter = UsageCounter(isAllowed: true, defaults: defaults, endpoint: endpoint, hardwareUUID: { self.uuid }, now: { date })

        await counter.countIfNeeded() // 503
        XCTAssertNil(defaults.string(forKey: UsageCounter.countedMonthDefaultsKey))
        await counter.countIfNeeded() // 204
        await counter.countIfNeeded() // already counted this month
        XCTAssertEqual(server.requests.count, 2)
        date += 1
        await counter.countIfNeeded() // a redirect is neither followed nor accepted
        XCTAssertEqual(defaults.string(forKey: UsageCounter.countedMonthDefaultsKey), "2026-12")
        await counter.countIfNeeded()
        XCTAssertEqual(defaults.string(forKey: UsageCounter.countedMonthDefaultsKey), "2027-01")
        XCTAssertEqual(server.requests.count, 4)

        for request in server.requests {
            let parts = request.components(separatedBy: "\r\n\r\n")
            XCTAssertEqual(parts.last, #"{"id":"\#(id)"}"#)
            var lines = parts[0].components(separatedBy: "\r\n")
            XCTAssertEqual(lines.removeFirst(), "POST /count HTTP/1.1")
            let headers = Dictionary(uniqueKeysWithValues: lines.map { line in
                let pair = line.split(separator: ":", maxSplits: 1)
                return (pair[0].lowercased(), pair[1].trimmingCharacters(in: .whitespaces))
            })
            // Any new header must be reviewed before it can leave the Mac.
            XCTAssertEqual(Set(headers.keys), ["host", "content-type", "connection", "accept", "user-agent", "accept-language", "content-length", "accept-encoding"])
            XCTAssertEqual(headers["user-agent"], "LocalScribe")
            XCTAssertEqual(headers["accept-language"], "en")
        }
    }

    func testTurnedOffDisallowedOrUnidentifiedMacSendsNothing() async throws {
        let server = try CountServer(statuses: [204])
        defer { server.stop() }
        let endpoint = try await server.endpoint()
        let defaults = makeDefaults()
        let counter = UsageCounter(isAllowed: true, defaults: defaults, endpoint: endpoint, hardwareUUID: { self.uuid })
        XCTAssertTrue(counter.isEnabled)
        counter.setEnabled(false)
        counter.start()
        await counter.countIfNeeded()
        XCTAssertFalse(UsageCounter(isAllowed: true, defaults: defaults, endpoint: endpoint).isEnabled)
        let debugBuild = UsageCounter(isAllowed: false, defaults: makeDefaults(), endpoint: endpoint, hardwareUUID: { self.uuid })
        debugBuild.start()
        await debugBuild.countIfNeeded()
        await UsageCounter(isAllowed: true, defaults: makeDefaults(), endpoint: endpoint, hardwareUUID: { nil }).countIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.requests, [])

        counter.setEnabled(true) // resumes without a relaunch
        for _ in 0..<100 where server.requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(server.requests.count, 1)
        counter.setEnabled(false)
    }

    func testAnonymousIDIsStableAndDoesNotContainTheUUID() {
        XCTAssertEqual(UsageCounter.anonymousID(hardwareUUID: uuid), id)
        XCTAssertEqual(UsageCounter.anonymousID(hardwareUUID: uuid.uppercased()), id)
        XCTAssertNotNil(UsageCounter.readHardwareUUID().flatMap(UUID.init(uuidString:)))
    }

    private func makeDefaults() -> UserDefaults {
        let name = "UsageCounterTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }
}

/// Records complete raw requests on loopback and answers with the given statuses in order.
private final class CountServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "UsageCounterTests.server")
    private var statuses: [Int]
    private var received: [String] = []

    var requests: [String] { queue.sync { received } }

    init(statuses: [Int]) throws {
        self.statuses = statuses
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, Data())
        }
        listener.start(queue: queue)
    }

    func endpoint() async throws -> URL {
        for _ in 0..<200 {
            if let port = listener.port, port.rawValue != 0 { return URL(string: "http://127.0.0.1:\(port.rawValue)/count")! }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.cannotConnectToHost)
    }

    func stop() { listener.cancel() }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, error in
            guard let self, error == nil, let data else { connection.cancel(); return }
            let buffer = buffer + data
            let text = String(decoding: buffer, as: UTF8.self)
            guard let end = text.range(of: "\r\n\r\n"), text[end.upperBound...].hasSuffix("}") else { self.read(connection, buffer); return }
            self.received.append(text)
            let status = self.statuses.isEmpty ? 500 : self.statuses.removeFirst()
            let location = status == 302 ? "Location: /elsewhere\r\n" : ""
            let answer = "HTTP/1.1 \(status) Fixture\r\n\(location)Content-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
