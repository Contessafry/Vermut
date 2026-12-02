import XCTest
@testable import CaskLauncherCore

final class EngineInstallSwapTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("vermut-swap-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    private func makeTree(_ url: URL, marker: String) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        try marker.write(to: url.appendingPathComponent("marker.txt"), atomically: true, encoding: .utf8)
    }

    private func marker(_ url: URL) -> String? {
        try? String(contentsOf: url.appendingPathComponent("marker.txt"), encoding: .utf8)
    }

    private func visibleAndHidden(_ url: URL) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    func testStagingIsHiddenSiblingOfEngine() {
        let engine = root.appendingPathComponent("staging", isDirectory: true)
        let staged = EngineInstallSwap.stagingURL(for: engine)
        XCTAssertEqual(staged.deletingLastPathComponent().path, root.path)
        XCTAssertTrue(staged.lastPathComponent.hasPrefix(".staging.installing-"))
        XCTAssertNotEqual(staged, EngineInstallSwap.stagingURL(for: engine))
    }

    func testReplaceSwapsInNewTreeAndRemovesOld() throws {
        let engine = root.appendingPathComponent("staging", isDirectory: true)
        let staged = EngineInstallSwap.stagingURL(for: engine)
        try makeTree(engine, marker: "old")
        try makeTree(staged, marker: "new")

        try EngineInstallSwap.replace(engine, with: staged)

        XCTAssertEqual(marker(engine), "new")
        XCTAssertEqual(visibleAndHidden(root), ["staging"], "no staged or previous leftovers")
    }

    func testReplaceWorksForFreshInstall() throws {
        let engine = root.appendingPathComponent("staging", isDirectory: true)
        let staged = EngineInstallSwap.stagingURL(for: engine)
        try makeTree(staged, marker: "new")

        try EngineInstallSwap.replace(engine, with: staged)

        XCTAssertEqual(marker(engine), "new")
        XCTAssertEqual(visibleAndHidden(root), ["staging"])
    }

    func testFailedSwapKeepsOldEngine() throws {
        let engine = root.appendingPathComponent("staging", isDirectory: true)
        try makeTree(engine, marker: "old")
        let missingStaged = EngineInstallSwap.stagingURL(for: engine) // never created

        XCTAssertThrowsError(try EngineInstallSwap.replace(engine, with: missingStaged))

        XCTAssertEqual(marker(engine), "old", "old engine must be restored when the second rename fails")
        XCTAssertEqual(visibleAndHidden(root), ["staging"])
    }

    /// The regression from QA: a writer drops `.vermut-version` into the old engine folder while the
    /// update runs. With a rename-based swap the old folder is moved as a whole, so that write
    /// cannot make the replacement fail ("directory not empty").
    func testConcurrentWriteIntoOldEngineDoesNotBreakSwap() throws {
        let engine = root.appendingPathComponent("staging", isDirectory: true)
        let staged = EngineInstallSwap.stagingURL(for: engine)
        try makeTree(engine, marker: "old")
        try makeTree(staged, marker: "new")
        try "11.21".write(
            to: engine.appendingPathComponent(WineEngineVersion.recordedFileName),
            atomically: true,
            encoding: .utf8
        )

        try EngineInstallSwap.replace(engine, with: staged)

        XCTAssertEqual(marker(engine), "new")
        XCTAssertNil(WineEngineVersion.readRecorded(fromEngineRoot: engine))
    }

    func testRemoveStaleSiblingsRestoresOrphanedPreviousEngine() throws {
        let engine = root.appendingPathComponent("staging", isDirectory: true)
        // Simulates a kill between the two renames: engine missing, old tree parked as `.previous-*`.
        let previous = root.appendingPathComponent(".staging.previous-\(UUID().uuidString)", isDirectory: true)
        let leftoverStage = root.appendingPathComponent(".staging.installing-\(UUID().uuidString)", isDirectory: true)
        try makeTree(previous, marker: "old")
        try makeTree(leftoverStage, marker: "half")

        EngineInstallSwap.removeStaleSiblings(of: engine)

        XCTAssertEqual(marker(engine), "old")
        XCTAssertEqual(visibleAndHidden(root), ["staging"])
    }

    func testRemoveStaleSiblingsLeavesOtherEnginesAlone() throws {
        let engine = root.appendingPathComponent("staging", isDirectory: true)
        let devel = root.appendingPathComponent("devel", isDirectory: true)
        try makeTree(engine, marker: "keep")
        try makeTree(devel, marker: "devel")
        let otherStage = root.appendingPathComponent(".devel.installing-\(UUID().uuidString)", isDirectory: true)
        try makeTree(otherStage, marker: "other")

        EngineInstallSwap.removeStaleSiblings(of: engine)

        XCTAssertEqual(marker(engine), "keep")
        XCTAssertTrue(fm.fileExists(atPath: otherStage.path))
    }

    func testInstalledVersionLookupDoesNotWriteIntoEngineFolder() throws {
        let engine = root.appendingPathComponent("staging", isDirectory: true)
        let app = engine.appendingPathComponent("Wine Staging.app/Contents", isDirectory: true)
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleShortVersionString": "11.20"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Info.plist"))

        XCTAssertEqual(WineEngineVersion.resolved(fromEngineRoot: engine), "11.20")
        XCTAssertNil(
            WineEngineVersion.readRecorded(fromEngineRoot: engine),
            "a read-only lookup must not create .vermut-version"
        )
    }
}
