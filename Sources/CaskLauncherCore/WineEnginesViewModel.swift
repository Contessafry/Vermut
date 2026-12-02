import Foundation
#if canImport(Combine)
import Combine
#endif

public enum WineEngineRowState: Equatable, Sendable {
    case included
    case installed
    case available(approxBytes: Int64?)
    case downloading(progress: Double)
    case failed(message: String)
}

public struct WineEngineRow: Identifiable, Equatable, Sendable {
    public var engine: WineEngine
    public var state: WineEngineRowState
    public var versionLabel: String
    public var updateAvailable: Bool
    public var isInUse: Bool

    public var id: String { engine.id }

    public init(
        engine: WineEngine,
        state: WineEngineRowState,
        versionLabel: String,
        updateAvailable: Bool = false,
        isInUse: Bool = false
    ) {
        self.engine = engine
        self.state = state
        self.versionLabel = versionLabel
        self.updateAvailable = updateAvailable
        self.isInUse = isInUse
    }

    public var canApplyUpdate: Bool {
        WineEngineVersion.canApplyUpdate(isInUse: isInUse, isBusy: false)
    }
}

/// Settings › Wine Engines + shared download sheet used by bottle pickers.
@MainActor
public final class WineEnginesViewModel: ObservableObject {
    @Published public private(set) var rows: [WineEngineRow] = []
    @Published public private(set) var gstreamer: GStreamerStatus = GStreamerProbe.probe()
    @Published public private(set) var busyEngine: WineEngine?
    @Published public private(set) var busyProgress: Double = 0
    @Published public var errorMessage: String?
    @Published public var pendingDownload: WineEngine?
    /// Latest Gcenx tags discovered from GitHub (never hardcoded).
    @Published public private(set) var latestCatalogVersions: [WineEngine: String] = [:]
    /// True after the user presses Annulla, until the download/extract task actually stops.
    @Published public private(set) var isCancelling = false
    /// Last update/download failure per engine, shown on that row (not above the list).
    private var lastFailure: [WineEngine: String] = [:]

    /// Approximate download size shown before confirming (from fallback assets when known).
    nonisolated public static let approximateDownloadBytes: [WineEngine: Int64] = [
        .staging: 210_000_000,
        .devel: 210_000_000
    ]

    private var downloadTask: Task<Void, Never>?
    private var catalogTask: Task<Void, Never>?
    private var replacingEngine: WineEngine?
    private var inUseTask: Task<Void, Never>?
    /// Engines a running store / custom bottle uses. Filled off the main thread by `refreshInUse()`;
    /// `refresh()` only reads it, so building rows never spawns `ps` (that blocked the main run loop
    /// inside the StateObject init and aborted SwiftUI with "cycle detected").
    @Published public private(set) var enginesInUse: Set<WineEngine> = []
    /// Last version seen per engine, reused while that engine is being replaced.
    private var lastKnownVersions: [WineEngine: String] = [:]
    private let isEngineInUse: @Sendable (WineEngine) -> Bool
    private let isEngineInstalled: @Sendable (WineEngine) -> Bool
    private let downloadEngine: @Sendable (WineEngine, Bool, @escaping @Sendable (Double) -> Void) async throws -> Void

    public init(
        isEngineInUse: @escaping @Sendable (WineEngine) -> Bool = { engine in
            WineManager.shared.isEngineInUse(engine)
        },
        isEngineInstalled: @escaping @Sendable (WineEngine) -> Bool = { engine in
            EngineManager.shared.isEngineInstalled(engine)
        },
        downloadEngine: @escaping @Sendable (WineEngine, Bool, @escaping @Sendable (Double) -> Void) async throws -> Void = { engine, replace, progress in
            try await EngineManager.shared.downloadEngine(engine, replaceExisting: replace, progress: progress)
        }
    ) {
        self.isEngineInUse = isEngineInUse
        self.isEngineInstalled = isEngineInstalled
        self.downloadEngine = downloadEngine
        refresh()
        refreshInUse()
    }

    deinit {
        inUseTask?.cancel()
    }

    /// Recomputes `enginesInUse` on a background thread and republishes rows on the main actor.
    public func refreshInUse() {
        inUseTask?.cancel()
        let check = isEngineInUse
        let candidates = WineEngine.allCases.filter { isEngineInstalled($0) }
        inUseTask = Task { [weak self] in
            let inUse = await Task.detached(priority: .utility) {
                Set(candidates.filter { check($0) })
            }.value
            guard !Task.isCancelled else { return }
            self?.enginesInUse = inUse
            self?.refresh()
        }
    }

    /// Fresh in-use answer for a decision (update gate); never runs on the main thread.
    private func engineIsInUseNow(_ engine: WineEngine) async -> Bool {
        let check = isEngineInUse
        return await Task.detached(priority: .userInitiated) { check(engine) }.value
    }

    public func refresh() {
        gstreamer = GStreamerProbe.probe()
        rows = WineEngine.allCases.map { engine in
            let installed = isEngineInstalled(engine)
            // Never probe (let alone write) inside an engine folder that is being replaced.
            let installedVersion: String?
            if busyEngine == engine {
                installedVersion = lastKnownVersions[engine]
            } else {
                installedVersion = EngineManager.shared.installedVersion(of: engine)
                lastKnownVersions[engine] = installedVersion
            }
            let catalogVersion = latestCatalogVersions[engine]
            let versionLabel = WineEngineVersion.displayVersion(
                isInstalled: installed,
                installedVersion: installedVersion,
                catalogVersion: catalogVersion,
                fallbackVersion: ComponentCatalog.fallback(for: engine).version
            ) ?? ""
            let updateAvailable = WineEngineVersion.isUpdateAvailable(
                engine: engine,
                isInstalled: installed,
                installedVersion: installedVersion,
                catalogVersion: catalogVersion
            )
            let inUse = installed && enginesInUse.contains(engine)
            let state: WineEngineRowState
            if engine == .grappleWine, installed {
                state = .included
            } else if busyEngine == engine {
                // Also while an installed engine is being updated, so the row shows the percentage.
                state = .downloading(progress: busyProgress)
            } else if let message = lastFailure[engine] {
                state = .failed(message: message)
            } else if installed {
                state = .installed
            } else {
                state = .available(approxBytes: Self.approximateDownloadBytes[engine])
            }
            return WineEngineRow(
                engine: engine,
                state: state,
                versionLabel: versionLabel,
                updateAvailable: updateAvailable,
                isInUse: inUse
            )
        }
    }

    public func refreshFromNetwork() async {
        var latest: [WineEngine: String] = [:]
        for engine in [WineEngine.staging, .devel] {
            if let first = await ComponentCatalog.listGcenxWineReleases(engine: engine).first {
                latest[engine] = first.version
            }
        }
        latestCatalogVersions = latest
        refresh()
    }

    public func requestDownload(_ engine: WineEngine, replaceExisting: Bool = false) {
        guard engine != .grappleWine else { return }
        guard busyEngine == nil, downloadTask == nil else { return }
        if isEngineInstalled(engine), !replaceExisting {
            refresh()
            return
        }
        if replaceExisting, !WineEngineVersion.canApplyUpdate(
            isInUse: enginesInUse.contains(engine),
            isBusy: busyEngine != nil
        ) {
            errorMessage = "Impossibile aggiornare: questo motore è in uso. Chiudi il gioco o lo store e riprova."
            refresh()
            return
        }
        replacingEngine = replaceExisting ? engine : nil
        pendingDownload = engine
    }

    public func confirmPendingDownload() {
        guard let engine = pendingDownload else { return }
        pendingDownload = nil
        startDownload(engine)
    }

    public func cancelPendingDownload() {
        pendingDownload = nil
    }

    public func startDownload(_ engine: WineEngine) {
        // A second Aggiorna must not start while a download or extract is still running,
        // including the window after Annulla when the UI has not yet settled.
        guard busyEngine == nil, downloadTask == nil else { return }
        isCancelling = false
        lastFailure[engine] = nil
        downloadTask = Task { [weak self] in
            await self?.runDownload(engine)
            self?.downloadTask = nil
        }
    }

    public func cancelDownload() {
        guard downloadTask != nil else { return }
        isCancelling = true
        downloadTask?.cancel()
        // Keep `busyEngine` until runDownload finishes so the row stays on
        // "Annullamento…" and a second Aggiorna cannot start.
    }

    public var pendingDownloadIsUpdate: Bool {
        guard let engine = pendingDownload else { return false }
        return replacingEngine == engine || isEngineInstalled(engine)
    }

    public func confirmSheetTitle(for engine: WineEngine) -> String {
        let version = latestCatalogVersions[engine].map { " \($0)" } ?? ""
        if replacingEngine == engine || isEngineInstalled(engine) {
            return "Aggiornare \(engine.userFacingName)\(version)?"
        }
        return "Download \(engine.userFacingName)\(version)?"
    }

    public func confirmSheetMessage(for engine: WineEngine) -> String {
        if replacingEngine == engine || isEngineInstalled(engine) {
            return "Il download sostituisce solo il motore Wine. Prefissi, bottiglie e dati di gioco restano invariati."
        }
        let mb = Self.approximateDownloadBytes[engine].map { "About \(Self.formatBytes($0)). " } ?? ""
        return "\(mb)The bottle keeps using the current engine until the download finishes. Versions come from Gcenx/macOS_Wine_builds, not a hardcoded list."
    }

    nonisolated public static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    /// Pure status label for pickers; `nonisolated` so tests and menu builders can call it freely.
    nonisolated public static func pickerStatusLabel(for engine: WineEngine) -> String {
        if engine == .grappleWine {
            return EngineManager.shared.isEngineInstalled(engine) ? "Included" : "Download"
        }
        if EngineManager.shared.isEngineInstalled(engine) {
            return "Installed"
        }
        if let bytes = approximateDownloadBytes[engine] {
            return "Download · \(formatBytes(bytes))"
        }
        return "Download"
    }

    /// Progress ticks only touch the busy row; no filesystem access while files are being swapped.
    private func applyProgress(_ value: Double, for engine: WineEngine) {
        guard busyEngine == engine else { return }
        busyProgress = value
        if let index = rows.firstIndex(where: { $0.engine == engine }) {
            rows[index].state = .downloading(progress: value)
        }
    }

    private func runDownload(_ engine: WineEngine) async {
        let replace = replacingEngine == engine
        let inUseNow = replace ? await engineIsInUseNow(engine) : false
        if Task.isCancelled { return }
        if replace, !WineEngineVersion.canApplyUpdate(
            isInUse: inUseNow,
            isBusy: false
        ) {
            errorMessage = "Impossibile aggiornare: questo motore è in uso. Chiudi il gioco o lo store e riprova."
            replacingEngine = nil
            refresh()
            return
        }
        busyEngine = engine
        busyProgress = 0
        isCancelling = false
        lastFailure[engine] = nil
        errorMessage = nil
        refresh()
        do {
            try await downloadEngine(engine, replace) { [weak self] value in
                Task { @MainActor in
                    self?.applyProgress(value, for: engine)
                }
            }
            replacingEngine = nil
            lastFailure[engine] = nil
            busyEngine = nil
            busyProgress = 0
            isCancelling = false
            refresh()
        } catch is CancellationError {
            busyEngine = nil
            busyProgress = 0
            isCancelling = false
            refresh()
        } catch {
            lastFailure[engine] = EngineUpdateFailure.userMessage(for: error)
            errorMessage = nil
            busyEngine = nil
            busyProgress = 0
            isCancelling = false
            refresh()
        }
    }
}
