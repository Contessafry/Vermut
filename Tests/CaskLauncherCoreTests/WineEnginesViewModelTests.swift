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
