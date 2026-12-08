import Foundation
import WidgetKit
import UsageModel
import UsageCollector

/// Owns the polling loop. Collection happens here and nowhere else: the widget
/// extension is sandboxed and can only read what this writes into the App Group.
@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var isFetching = false

    /// Matches the Tauri widget's INTERVAL_MS.
    static let interval: TimeInterval = 60

    private let store = ChannelSnapshotStore()
    private let alerts = AlertCenter()
    private var loop: Task<Void, Never>?
    /// Set once macOS refuses the snapshot write. Asking again on every poll
    /// would only repeat the refusal (or the prompt), so the panel carries on
    /// and the widget waits for the next launch.
    private var snapshotWriteDenied = false

    init() {
        // Show the last reading immediately rather than an empty panel while
        // the first collection runs.
        snapshot = try? store.load()
        alerts.loadThresholds()
        start()
    }

    func start() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(Self.interval))
            }
        }
    }

    func refresh() async {
        guard !isFetching else { return }
        isFetching = true
        defer { isFetching = false }

        let next = Snapshot(providers: await Collector.collectAll())
        snapshot = next
        alerts.check(next.providers)
        guard !snapshotWriteDenied else { return }
        do {
            try store.save(next)
            // The host pushes; the widget's own timeline is only a fallback.
            WidgetCenter.shared.reloadAllTimelines()
        } catch {
            if Self.isPermissionDenied(error) { snapshotWriteDenied = true }
            NSLog("snapshot save failed: \(error.localizedDescription)")
        }
    }

    /// A refusal, as opposed to a passing failure such as a full disk, which is
    /// worth retrying on the next poll.
    private static func isPermissionDenied(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteNoPermission { return true }
        let posix = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError ?? (error as NSError)
        return posix.domain == NSPOSIXErrorDomain && (posix.code == Int(EPERM) || posix.code == Int(EACCES))
    }
}
