import Foundation
import Testing
@testable import ArchiveCore

/// Not tests of correctness: measurements of what the app's heaviest routine
/// job costs on a real-sized archive. They run only when pointed at one
/// (`make measure` builds a 3,000-meeting archive and does that), and print
/// their numbers; the limits they assert are the ones the README quotes.
@Suite struct Measurements {
    private static let archive = ProcessInfo.processInfo.environment["MEETING_ARCHIVE_MEASURE_DB"]

    /// The most memory this process has ever needed, the figure Activity
    /// Monitor shows as "Memory".
    private static func peakFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.ledger_phys_footprint_peak) : 0
    }

    @Test(.enabled(if: archive != nil))
    func aNightlyBackupOfALargeArchive() async throws {
        let source = URL(fileURLWithPath: try #require(Self.archive))
        let scratch = try Scratch()
        let store = try ArchiveStore(url: source, mode: .readOnly)
        let size = (try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value ?? 0
        let before = Self.peakFootprint()
        let started = Date()
        let snapshot = try await store.backup(to: scratch.file("backups"), createDestination: true)
        let seconds = Date().timeIntervalSince(started)
        let peak = Self.peakFootprint()
        let packed = (try FileManager.default.attributesOfItem(atPath: snapshot.path)[.size] as? NSNumber)?.int64Value ?? 0
        print(String(format: "MEASURED backup: archive %.0f MB -> snapshot %.0f MB in %.1f s; peak memory %.0f MB (was %.0f MB before)",
                     Double(size) / 1e6, Double(packed) / 1e6, seconds, Double(peak) / 1e6, Double(before) / 1e6))
        // A backup must stream. If it ever reads the archive into memory, the
        // peak jumps by the archive's size and this trips.
        #expect(peak - before < 64_000_000)
    }
}
