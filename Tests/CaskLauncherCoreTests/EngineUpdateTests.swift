import XCTest
@testable import CaskLauncherCore

final class EngineUpdateTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("vermut-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        EngineUpdateLock.resetForTests()
    }

    override func tearDownWithError() throws {
        EngineUpdateLock.resetForTests()
        try? fm.removeItem(at: root)
    }

    private func engineURL() -> URL {
        root.appendingPathComponent("staging", isDirectory: true)
    }

    private func writeEngineTree(_ url: URL, version: String) throws {
        let bin = url.appendingPathComponent("bin", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("wine-\(version)".utf8).write(to: bin.appendingPathComponent("wine"))
        try Data("wineserver-\(version)".utf8).write(to: bin.appendingPathComponent("wineserver"))
        try WineEngineVersion.writeRecorded(version, toEngineRoot: url)
    }

    private func hiddenSiblings() -> [String] {
        ((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix(".") }
            .sorted()
    }

    private func extractWriting(_ version: String) -> (URL, URL) async throws -> Void {
        { _, dest in
            try self.writeEngineTree(dest, version: version)
        }
    }

    func testInstallFromArchiveSwapsInNewEngine() async throws {
        let engine = engineURL()
        try writeEngineTree(engine, version: "11.20")
        let archive = root.appendingPathComponent("staging.tar.xz")
        try Data().write(to: archive)

        try await EngineUpdate.installFromArchive(
            archive,
            into: engine,
            engine: .staging,
            version: "11.21",
            extract: extractWriting("11.21")
        )

        XCTAssertEqual(WineEngineVersion.readRecorded(fromEngineRoot: engine), "11.21")
        XCTAssertEqual(
            try String(contentsOf: engine.appendingPathComponent("bin/wine"), encoding: .utf8),
            "wine-11.21"
        )
        XCTAssertTrue(hiddenSiblings().isEmpty)
    }

    func testCancelBeforeExtractLeavesOldEngineAndNoLeftovers() async throws {
        let engine = engineURL()
        try writeEngineTree(engine, version: "11.20")
        let archive = root.appendingPathComponent("staging.tar.xz")
        try Data().write(to: archive)
        var extractCount = 0

        let task = Task {
            try await Task.sleep(nanoseconds: 200_000_000)
            try await EngineUpdate.installFromArchive(
                archive,
                into: engine,
                engine: .staging,
                version: "11.21",
                extract: { _, dest in
                    extractCount += 1
                    try self.writeEngineTree(dest, version: "11.21")
                }
            )
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("unexpected \(error)")
        }

        XCTAssertEqual(extractCount, 0)
        XCTAssertEqual(WineEngineVersion.readRecorded(fromEngineRoot: engine), "11.20")
        XCTAssertEqual(
            try String(contentsOf: engine.appendingPathComponent("bin/wine"), encoding: .utf8),
            "wine-11.20"
        )
        XCTAssertTrue(hiddenSiblings().isEmpty, "cancelled update must not leave staging leftovers: \(hiddenSiblings())")
    }

    func testCancelDuringExtractDoesNotSwap() async throws {
        let engine = engineURL()
        try writeEngineTree(engine, version: "11.20")
        let archive = root.appendingPathComponent("staging.tar.xz")
        try Data().write(to: archive)

        let entered = expectation(description: "extract started")
        let gate = ExpectationGate()
        var swapped = false

        let task = Task {
            try await EngineUpdate.installFromArchive(
                archive,
                into: engine,
                engine: .staging,
                version: "11.21",
                extract: { _, dest in
                    entered.fulfill()
                    await gate.wait()
                    try Task.checkCancellation()
                    try self.writeEngineTree(dest, version: "11.21")
                    swapped = true
                }
            )
        }

        await fulfillment(of: [entered], timeout: 2)
        task.cancel()
        gate.open()
        do {
            try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("unexpected \(error)")
        }

        XCTAssertFalse(swapped)
        XCTAssertEqual(WineEngineVersion.readRecorded(fromEngineRoot: engine), "11.20")
        XCTAssertTrue(hiddenSiblings().isEmpty, "staging dir must be cleaned: \(hiddenSiblings())")
    }

    func testConcurrentUpdateGuardAllowsOnlyOneEngineAtATime() {
        XCTAssertTrue(EngineUpdateLock.tryBegin(.staging))
        XCTAssertFalse(EngineUpdateLock.tryBegin(.staging), "second update of the same engine must be rejected")
        XCTAssertTrue(EngineUpdateLock.tryBegin(.devel), "a different engine can start")
        EngineUpdateLock.end(.staging)
        XCTAssertTrue(EngineUpdateLock.tryBegin(.staging))
    }

    func testChecksumFailureMessageIsItalianAndDoesNotClaimRevert() {
        let message = EngineUpdateFailure.userMessage(
            for: DownloadError.checksumMismatch(expected: "aa", actual: "bb")
        )
        XCTAssertTrue(message.contains("Aggiornamento non riuscito"))
        XCTAssertTrue(message.contains("invariato"))
        XCTAssertFalse(message.localizedCaseInsensitiveContains("engine not found"))
        XCTAssertFalse(message.localizedCaseInsensitiveContains("reverting"))
    }
}

/// Async gate used to hold `extract` until the test cancels the parent task.
private final class ExpectationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isOpen {
                lock.unlock()
                cont.resume()
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        pending.forEach { $0.resume() }
    }
}

final class DownloadCancellationTests: XCTestCase {
    func testCancelledDownloadStopsTheTransferAndRemovesPartial() async throws {
        let server = try SlowHTTPServer.start()
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("vermut-dl-\(UUID().uuidString).bin")
        defer {
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: dest.path + ".partial"))
        }

        let started = expectation(description: "bytes arrived")
        started.assertForOverFulfill = false
        let task = Task {
            try await DownloadClient.download(from: server, to: dest, progress: { value in
                if value > 0 { started.fulfill() }
            })
        }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        do {
            try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("unexpected \(error)")
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: dest.path + ".partial"),
            "cancelled download must remove the .partial file"
        )
    }
}

/// Local server that streams a large body slowly so the test can cancel mid-transfer.
private enum SlowHTTPServer {
    private static let lock = NSLock()
    private static var process: Process?
    private static var url: URL?

    static func start() throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        if let url { return url }

        let script = FileManager.default.temporaryDirectory
            .appendingPathComponent("vermut-slow-http-\(UUID().uuidString).py")
        let source = """
import socket, threading, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('127.0.0.1', 0)); s.listen(8)
print(s.getsockname()[1], flush=True)
def handle(c):
    try:
        c.recv(4096)
        body = b'x' * (256 * 1024)
        c.sendall(b'HTTP/1.1 200 OK\\r\\nContent-Length: 104857600\\r\\n\\r\\n')
        for _ in range(400):
            c.sendall(body)
            time.sleep(0.2)
    except Exception:
        pass
    finally:
        try:
            c.close()
        except Exception:
            pass
while True:
    c, _ = s.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
"""
        try source.write(to: script, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        // First line is the bound port.
        var portData = Data()
        while !portData.contains(UInt8(ascii: "\n")), portData.count < 16 {
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            portData.append(chunk)
        }
        let portString = String(data: portData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let port = Int(portString), port > 0 else {
            process.terminate()
            throw DownloadError.failed
        }
        self.process = process
        let url = URL(string: "http://127.0.0.1:\(port)/wine.tar.xz")!
        self.url = url
        return url
    }
}
