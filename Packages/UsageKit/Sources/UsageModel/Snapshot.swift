import Foundation
import Security

/// What the host app hands the widget through the App Group container.
///
/// `capturedAt` exists so the widget can tell "nothing changed" from "the host
/// died an hour ago" — a stale reading rendered as if fresh is worse than no
/// reading, since the whole point is knowing how much quota is left.
public struct Snapshot: Codable, Sendable {
    public var providers: [Provider]
    public var capturedAt: Date

    public init(providers: [Provider], capturedAt: Date = Date()) {
        self.providers = providers
        self.capturedAt = capturedAt
    }

    public var age: TimeInterval { Date().timeIntervalSince(capturedAt) }

    /// Beyond this the widget marks itself stale rather than showing the
    /// numbers plainly. Generous, because WidgetKit refresh is best-effort.
    public static let staleAfter: TimeInterval = 10 * 60
    public var isStale: Bool { age > Self.staleAfter }
}

/// Where a snapshot lives. Behind a protocol because Phase 0 left two working
/// channels: the App Group (chosen) and the widget's own sandbox container
/// (fallback, needs no entitlement). See docs/data-channel.md.
public protocol SnapshotStore {
    func load() throws -> Snapshot
    func save(_ snapshot: Snapshot) throws
}

public struct AppGroupSnapshotStore: SnapshotStore {
    /// MUST be team-ID prefixed. An unprefixed id silently half-works: the
    /// container is created and the unsandboxed host writes into it, and only
    /// the sandboxed widget's read is denied. See docs/data-channel.md.
    public static let groupID = "VG87LBRMTR.group.com.erickmenezes.AIUsage"

    public init() {}

    public enum StoreError: Error, LocalizedError {
        case noContainer
        public var errorDescription: String? {
            "App Group container unavailable — check the application-groups entitlement on both targets."
        }
    }

    static func url() throws -> URL {
        guard let dir = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: groupID)
        else { throw StoreError.noContainer }
        return dir.appendingPathComponent("snapshot.json")
    }

    public func load() throws -> Snapshot {
        try Snapshot.read(from: Self.url())
    }

    public func save(_ snapshot: Snapshot) throws {
        try Snapshot.write(snapshot, to: Self.url())
    }
}

/// The widget extension's own sandbox container.
///
/// Needs no entitlement at all, which is what makes it the channel that
/// survives ad-hoc signing: App Groups are a restricted entitlement, so an
/// unsigned build downloaded from a release would leave the widget reading an
/// empty container forever. The extension sees this path as its own
/// NSHomeDirectory; the host, being unsandboxed, writes to it absolutely.
public struct ContainerSnapshotStore: SnapshotStore {
    public static let widgetBundleID = "com.erickmenezes.AIUsage.Widget"

    public init() {}

    static func hostURL() -> URL {
        realHome
            .appendingPathComponent("Library/Containers/\(widgetBundleID)/Data/snapshot.json")
    }

    /// Inside the sandbox the container IS home, so the same file is reached by
    /// a different path than the one the host writes.
    static func readerURL() -> URL {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        return home.path == realHome.path
            ? hostURL()
            : home.appendingPathComponent("snapshot.json")
    }

    /// The real home, bypassing the sandbox redirect NSHomeDirectory applies.
    static var realHome: URL {
        guard let pw = getpwuid(getuid()) else { return URL(fileURLWithPath: NSHomeDirectory()) }
        return URL(fileURLWithPath: String(cString: pw.pointee.pw_dir))
    }

    public func load() throws -> Snapshot {
        try Snapshot.read(from: Self.readerURL())
    }

    public func save(_ snapshot: Snapshot) throws {
        try Snapshot.write(snapshot, to: Self.hostURL())
    }
}

/// Uses the one channel this build's signature can actually reach.
///
/// The host must not touch the other one. On recent macOS an unsandboxed app
/// that opens a container it does not own (the App Group of a team it is not
/// signed by, or another app's sandbox container) makes the system ask the user
/// to let it "access data from other apps". Writing both channels on every poll
/// turned that into a prompt for builds of either kind.
///
/// The signature decides: a build signed by the App Group's team has the group
/// (channel C in docs/data-channel.md); an ad-hoc build, which has no team and
/// cannot carry the group, uses the widget's own container (channel B). The host
/// and the widget are signed together, so both sides pick the same channel.
public struct ChannelSnapshotStore: SnapshotStore {
    private let store: SnapshotStore

    public init() {
        store = Self.signedByGroupTeam ? AppGroupSnapshotStore() : ContainerSnapshotStore()
    }

    public func load() throws -> Snapshot { try store.load() }
    public func save(_ snapshot: Snapshot) throws { try store.save(snapshot) }

    /// Whether this process is signed by the team that owns the App Group.
    ///
    /// Read from the code signature rather than from an entitlement: a
    /// development build signed by the team does not carry
    /// `com.apple.developer.team-identifier`, so that entitlement says nothing.
    static var signedByGroupTeam: Bool {
        guard let team = signingTeam() else { return false }
        return AppGroupSnapshotStore.groupID.hasPrefix(team + ".")
    }

    /// The team identifier of this process's signature; nil when ad-hoc signed.
    static func signingTeam() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any]
        else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }
}

extension Snapshot {
    static func read(from url: URL) throws -> Snapshot {
        try decoder.decode(Snapshot.self, from: Data(contentsOf: url))
    }

    static func write(_ snapshot: Snapshot, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(snapshot).write(to: url, options: .atomic)
    }
}

extension Snapshot {
    public static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
    public static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
