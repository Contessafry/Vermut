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

/// Serializes engine installs so a second Aggiorna cannot start while the first is still extracting.
enum EngineUpdateLock {
    private static let lock = NSLock()
    private static var inProgress: Set<WineEngine> = []

    static func tryBegin(_ engine: WineEngine) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inProgress.insert(engine).inserted
    }

    static func end(_ engine: WineEngine) {
        lock.lock()
        inProgress.remove(engine)
        lock.unlock()
    }

    /// Test hook: clears the lock between cases.
    static func resetForTests() {
        lock.lock()
        inProgress.removeAll()
        lock.unlock()
    }
}

enum EngineUpdate {
    /// Extract an already-downloaded archive into a staging sibling and swap it in.
    /// Checks cancellation before extract and before the swap. On cancel or failure the
    /// staging directory is removed and the installed engine is left untouched.
    static func installFromArchive(
        _ archive: URL,
        into engineURL: URL,
        engine: WineEngine,
        version: String,
        extract: (URL, URL) async throws -> Void,
        fileManager: FileManager = .default
    ) async throws {
        try Task.checkCancellation()
        EngineInstallSwap.removeStaleSiblings(of: engineURL, fileManager: fileManager)
        let stagedURL = EngineInstallSwap.stagingURL(for: engineURL)
        do {
            try fileManager.createDirectory(at: stagedURL, withIntermediateDirectories: true)
            try Task.checkCancellation()
            try await extract(archive, stagedURL)
            try Task.checkCancellation()

            guard let layout = EngineLayout.resolve(installRoot: stagedURL) else {
                throw EngineError.wineBinaryNotFound(stagedURL.path)
            }
            if engine.supportsDXMT,
               let overlay = layout.bundledDXMTOverlay()
                ?? OverlayLayout.resolve(installRoot: PathManager.shared.dxmtURL()) {
                try DXMTUnixLib.installIfNeeded(overlay: overlay, engine: layout)
                try DXMTWindowsDLLs.installIntoEngine(overlay: overlay, engine: layout)
            }

            try WineEngineVersion.writeRecorded(version, toEngineRoot: stagedURL)
            try Task.checkCancellation()
            if UninstallPersistenceGate.writesSuppressed { throw CancellationError() }
            try EngineInstallSwap.replace(engineURL, with: stagedURL, fileManager: fileManager)
        } catch {
            try? fileManager.removeItem(at: stagedURL)
            throw error
        }
    }
}

/// User-facing copy for a failed engine update. The installed engine is never reverted.
enum EngineUpdateFailure {
    static func userMessage(for error: Error) -> String {
        if let download = error as? DownloadError {
            switch download {
            case .checksumMismatch:
                return "Aggiornamento non riuscito: il file scaricato non è valido. Il motore installato è rimasto invariato."
            case .httpFailure, .network, .failed, .invalidURL:
                return "Aggiornamento non riuscito: download interrotto. Il motore installato è rimasto invariato."
            }
        }
        if let engine = error as? EngineError, case .updateAlreadyInProgress = engine {
            return "Aggiornamento già in corso."
        }
        return "Aggiornamento non riuscito. Il motore installato è rimasto invariato."
    }
}
