import Foundation

/// Atomic engine replacement: build the new tree in a hidden sibling directory, then swap by rename.
///
/// Both directories live in the same parent (same volume), so `moveItem` is a rename. The old engine
/// is only removed after the new one is in place; if the second rename fails the old one is put back.
enum EngineInstallSwap {
    private static let stagingMarker = ".installing-"
    private static let previousMarker = ".previous-"

    static func stagingURL(for engineURL: URL) -> URL {
        sibling(of: engineURL, marker: stagingMarker)
    }

    /// Moves `staged` to `engineURL`, keeping the previous engine until the move succeeded.
    static func replace(
        _ engineURL: URL,
        with staged: URL,
        fileManager: FileManager = .default
    ) throws {
        let hadPrevious = fileManager.fileExists(atPath: engineURL.path)
        let previous = sibling(of: engineURL, marker: previousMarker)
        if hadPrevious {
            try fileManager.moveItem(at: engineURL, to: previous)
        }
        do {
            try fileManager.moveItem(at: staged, to: engineURL)
        } catch {
            if hadPrevious {
                try? fileManager.moveItem(at: previous, to: engineURL)
            }
            throw error
        }
        if hadPrevious {
            try? fileManager.removeItem(at: previous)
        }
    }

    /// Recovers from a crash or force quit in the middle of an update: restores an orphaned old engine,
    /// then removes leftover staging / previous directories.
    static func removeStaleSiblings(of engineURL: URL, fileManager: FileManager = .default) {
        let parent = engineURL.deletingLastPathComponent()
        let base = ".\(engineURL.lastPathComponent)"
        guard let names = try? fileManager.contentsOfDirectory(atPath: parent.path) else { return }
        // Killed between the two renames: the old engine is still intact in `.previous-*`; put it back.
        if !fileManager.fileExists(atPath: engineURL.path),
           let previous = names.first(where: { $0.hasPrefix(base + previousMarker) }) {
            try? fileManager.moveItem(at: parent.appendingPathComponent(previous), to: engineURL)
        }
        for name in names where name.hasPrefix(base + stagingMarker) || name.hasPrefix(base + previousMarker) {
            try? fileManager.removeItem(at: parent.appendingPathComponent(name))
        }
    }

    private static func sibling(of engineURL: URL, marker: String) -> URL {
        engineURL.deletingLastPathComponent()
            .appendingPathComponent(".\(engineURL.lastPathComponent)\(marker)\(UUID().uuidString)", isDirectory: true)
    }
}
