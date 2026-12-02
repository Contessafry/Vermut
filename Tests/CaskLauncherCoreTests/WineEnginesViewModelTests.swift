import XCTest
@testable import CaskLauncherCore

private final class InUseProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var onMain = false

    func record() {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        if Thread.isMainThread { onMain = true }
    }

    var snapshot: (calls: Int, onMain: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (calls, onMain)
    }
}

@MainActor
final class WineEnginesViewModelTests: XCTestCase {
    /// B1 regression: the in-use check runs `ps` (Process); doing that inside the StateObject init
    /// on the main thread aborted SwiftUI. Init must return without calling it.
    func testInitDoesNotRunInUseCheckSynchronously() {
        let probe = InUseProbe()
        _ = WineEnginesViewModel(
            isEngineInUse: { _ in probe.record(); return false },
            isEngineInstalled: { _ in true }
        )
        XCTAssertEqual(probe.snapshot.calls, 0)
    }

    func testInUseCheckRunsOffMainAndPublishesResult() async {
        let probe = InUseProbe()
        let model = WineEnginesViewModel(
            isEngineInUse: { engine in probe.record(); return engine == .staging },
            isEngineInstalled: { $0 != .grappleWine }
        )
        let deadline = Date().addingTimeInterval(5)
        while model.enginesInUse.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(model.enginesInUse, [.staging])
        XCTAssertGreaterThan(probe.snapshot.calls, 0)
        XCTAssertFalse(probe.snapshot.onMain, "in-use check must not run on the main thread")
    }

    func testRefreshDoesNotCallInUseCheck() {
        let probe = InUseProbe()
        let model = WineEnginesViewModel(
            isEngineInUse: { _ in probe.record(); return false },
            isEngineInstalled: { _ in false }
        )
        model.refresh()
        model.refresh()
        XCTAssertEqual(probe.snapshot.calls, 0)
    }

    func testCancelKeepsBusyUntilWorkStopsAndBlocksASecondStart() async {
        let started = expectation(description: "download started")
        started.assertForOverFulfill = false
        let model = WineEnginesViewModel(
            isEngineInUse: { _ in false },
            isEngineInstalled: { $0 == .staging },
            downloadEngine: { _, _, progress in
                progress(0.02)
                started.fulfill()
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                throw CancellationError()
            }
        )
        model.startDownload(.staging)
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(model.busyEngine, .staging)

        model.cancelDownload()
        XCTAssertTrue(model.isCancelling)
        XCTAssertEqual(model.busyEngine, .staging, "UI must stay busy until the work actually stops")

        // A second start must be ignored while the first task is winding down.
        model.startDownload(.staging)
        XCTAssertEqual(model.busyEngine, .staging)

        let deadline = Date().addingTimeInterval(5)
        while model.busyEngine != nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(model.busyEngine)
        XCTAssertFalse(model.isCancelling)
        XCTAssertEqual(model.rows.first(where: { $0.engine == .staging })?.state, .installed)
    }

    func testChecksumFailureShowsItalianMessageOnTheRowAndNotAboveTheList() async {
        let finished = expectation(description: "download finished")
        let model = WineEnginesViewModel(
            isEngineInUse: { _ in false },
            isEngineInstalled: { $0 == .staging },
            downloadEngine: { _, _, _ in
                defer { finished.fulfill() }
                throw DownloadError.checksumMismatch(expected: "aa", actual: "bb")
            }
        )
        model.startDownload(.staging)
        await fulfillment(of: [finished], timeout: 2)
        let deadline = Date().addingTimeInterval(2)
        while model.busyEngine != nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(model.errorMessage, "failure must not use the list-level banner that shifts layout")
        guard case .failed(let message) = model.rows.first(where: { $0.engine == .staging })?.state else {
            return XCTFail("expected failed row, got \(String(describing: model.rows.first(where: { $0.engine == .staging })?.state))")
        }
        XCTAssertTrue(message.contains("Aggiornamento non riuscito"))
        XCTAssertTrue(message.contains("invariato"))
    }
}

final class ProcessPipeNoRunLoopTests: XCTestCase {
    func testRunReadingStdoutDrainsLargeOutputWithoutDeadlock() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/seq")
        process.arguments = ["1", "60000"]
        let data = try ProcessPipe.runReadingStdout(process)
        XCTAssertGreaterThan(data.count, 64 * 1024)
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
