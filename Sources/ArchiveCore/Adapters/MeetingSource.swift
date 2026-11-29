import Foundation

/// The Target of the Adapter pattern (GoF, object form): anything the archive
/// can pull meetings from.
///
/// The archive depends only on this protocol. Each provider is an *adaptee*
/// that knows nothing about the archive (`JamieExport`, `GranolaClient`),
/// wrapped by an *adapter* that holds it by composition and translates its
/// records into `Meeting` (`JamieCSVAdapter`, `GranolaAPIAdapter`). Supporting
/// another note-taker means adding one such pair; nothing else changes.
public protocol MeetingSource: Sendable {
    /// Stable source name; becomes `Meeting.source` and the `sync_runs.source`
    /// key. Never changes once data exists under it (SPEC §1).
    var name: String { get }

    /// One line recorded with each sync run: which file or API it came from.
    var detail: String { get }

    /// Meetings changed after `since` (an ISO-8601 UTC time), or all when nil.
    /// Sources that can't filter (files) ignore `since`; the store skips
    /// unchanged meetings cheaply. An adapter never writes to the archive.
    func meetings(since: String?) async throws -> [Meeting]
}

extension MeetingSource {
    public var detail: String { name }
}
