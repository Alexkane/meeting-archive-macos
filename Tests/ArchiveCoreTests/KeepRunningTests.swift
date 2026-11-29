import Foundation
import Testing
@testable import ArchiveCore

/// A provider that answers only when the test lets it.
private actor Gate {
    private(set) var calls = 0
    private var open = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        calls += 1
        if open { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        open = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

private struct GatedSource: MeetingSource {
    let name = "granola"
    let gate: Gate
    func meetings(since: String?) async throws -> [Meeting] {
        await gate.pass()
        return [meeting("1", source: "granola", text: "late news")]
    }
}

/// Time that moves only when the code under test waits.
private final class FakeTime: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 0
    var now: TimeInterval { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

@Suite struct SyncOnReadNeverKeepsTheAssistantWaiting {
    private func refresher(_ url: URL, _ gate: Gate, _ time: FakeTime) -> Refresher {
        // No throttle, so that "one at a time" is tested by itself: with the
        // usual five-minute interval the throttle would hide a second refresh.
        Refresher(archiveURL: { url }, sources: [{ GatedSource(gate: gate) }], minInterval: 0,
                  clock: { time.now }, pause: { seconds in
                      time.advance(seconds)
                      await Task.yield()
                  })
    }

    @Test func aSlowRefreshIsLeftToFinishBehindTheAnswer() async throws {
        let scratch = try Scratch()
        let url = scratch.file("m.db")
        let gate = Gate(), time = FakeTime()
        let refresher = refresher(url, gate, time)

        #expect(await refresher.maybeRefresh(waitingAtMost: 2.5) == ["refresh still running"])
        #expect(time.now == 2.5)                     // it waited the limit and no longer
        #expect(await refresher.isRunning)
        // The fetch runs on its own; give it a moment to reach the provider.
        while await gate.calls == 0 { try await Task.sleep(nanoseconds: 2_000_000) }

        // A second question while it is still going neither waits again nor
        // starts a second fetch of the same notes.
        let before = time.now
        #expect(await refresher.maybeRefresh(waitingAtMost: 2.5) == [])
        #expect(time.now == before)
        #expect(await gate.calls == 1)

        // When the provider finally answers, the meetings land without anyone asking again.
        await gate.release()
        while await refresher.isRunning { try await Task.sleep(nanoseconds: 2_000_000) }
        #expect(try await ArchiveStore(url: url, mode: .readOnly).search("news").count == 1)
    }

    @Test func aQuickRefreshIsWaitedForAsBefore() async throws {
        let scratch = try Scratch()
        let gate = Gate()
        await gate.release()
        let url = scratch.file("m.db")
        // Real time here: the work is real (a database is created and written),
        // and the point is that it finishes well inside the limit.
        let refresher = Refresher(archiveURL: { url }, sources: [{ GatedSource(gate: gate) }], minInterval: 300)
        let started = Date()
        #expect(await refresher.maybeRefresh(waitingAtMost: 2.5) == ["granola: 1 new, 0 updated"])
        #expect(Date().timeIntervalSince(started) < 2.0)
        #expect(await refresher.isRunning == false)
    }
}

extension SyncOnReadNeverKeepsTheAssistantWaiting {
    /// What a Keychain prompt does: the call that builds the source simply
    /// doesn't return. The limit has to hold anyway.
    ///
    /// The bound is "well before the blocked call returns", not "within 0.2 s
    /// plus a little". This test runs beside 160 others, and on GitHub's
    /// three-core machines their database work keeps the async threads busy:
    /// the answer took 0.78 s and 1.88 s there with nothing blocked at all,
    /// so a tight bound measured the machine's queue, not this code. A
    /// five-second block with a four-second bound still fails if the answer
    /// waits for the blocked call, which is what it caught before the key
    /// read was moved off the async threads (`Refresher.offThePool`): run
    /// alone with those threads cut to one
    /// (LIBDISPATCH_COOPERATIVE_POOL_STRICT=1), the answer then waited the
    /// whole block.
    @Test func aSourceThatBlocksBeforeItEvenStartsDoesNotHoldUpTheAnswer() async throws {
        let scratch = try Scratch()
        let url = scratch.file("m.db")
        let block: TimeInterval = 5
        let refresher = Refresher(archiveURL: { url }, sources: [{
            Thread.sleep(forTimeInterval: block)
            throw LiveSourceError.noGranolaKey
        }], minInterval: 300)
        let started = Date()
        #expect(await refresher.maybeRefresh(waitingAtMost: 0.2) == ["refresh still running"])
        #expect(Date().timeIntervalSince(started) < block - 1)
        while await refresher.isRunning { try await Task.sleep(nanoseconds: 20_000_000) }
    }
}

@Suite struct Presence {
    @Test func onlyOneProcessHoldsItAndLettingGoIsSeenAtOnce() throws {
        let scratch = try Scratch()
        let url = scratch.file("support/app.lock")
        #expect(!AppPresence.isHeld(at: url))        // never created: the app has never run

        do {
            guard case .held(let running) = AppPresence.claim(url: url) else {
                Issue.record("the first claim should succeed")
                return
            }
            #expect(AppPresence.isHeld(at: url))
            // A second copy of the app is told so, rather than "couldn't check".
            guard case .alreadyRunning = AppPresence.claim(url: url) else {
                Issue.record("a second claim should report the app as already running")
                return
            }
            withExtendedLifetime(running) {}
        }
        // What a crash looks like from outside: the holder is simply gone.
        #expect(!AppPresence.isHeld(at: url))
        guard case .held = AppPresence.claim(url: url) else {
            Issue.record("the lock should be free again")
            return
        }
    }

    /// The app must still open when its support folder can't be written:
    /// quitting as "already running" there would lock the user out for a
    /// reason nothing on screen explains.
    @Test func anUnwritableFolderIsNotMistakenForARunningApp() throws {
        let scratch = try Scratch()
        try Data().write(to: scratch.file("not-a-folder"))
        guard case .unavailable = AppPresence.claim(url: scratch.file("not-a-folder/app.lock")) else {
            Issue.record("a lock that can't be created is unavailable, not held by someone else")
            return
        }
    }
}

@Suite struct KeepingTheAppRunning {
    private func decide(running: Bool = false, setup: Bool = true, keep: Bool = true, quit: Bool = false,
                        test: Bool = false) -> Bool {
        KeepRunning.shouldReopen(appRunning: running, setupDone: setup, keepRunning: keep, quitByUser: quit, testHome: test)
    }

    @Test func theAppIsBroughtBackOnlyWhenItStoppedWithoutBeingAsked() {
        #expect(decide())                      // crashed or was killed: reopen
        #expect(!decide(running: true))        // nothing to do
        #expect(!decide(quit: true))           // the user chose Quit: leave it closed
        #expect(!decide(keep: false))          // the user turned Keep Running off
        #expect(!decide(setup: false))         // never pop the setup window over Claude
        #expect(!decide(test: true))           // a test never launches a real app
    }

    @Test func theAppIsFoundFromItsHelper() {
        #expect(KeepRunning.appBundle(forHelper: "/Applications/Meeting Archive.app/Contents/Helpers/meeting-archive-mcp")?.path
            == "/Applications/Meeting Archive.app")
        // Run from a build folder or a bundle Claude unpacked: there is no app around it to open.
        #expect(KeepRunning.appBundle(forHelper: "/Users/pat/project/.build/debug/meeting-archive-mcp") == nil)
        #expect(KeepRunning.appBundle(forHelper: "/tmp/Helpers/meeting-archive-mcp") == nil)
    }

    @Test func aTestHomeNeverOpensAnything() throws {
        let scratch = try Scratch()
        let environment = AppEnvironment(variables: ["MEETING_ARCHIVE_HOME": scratch.url.path])
        #expect(!KeepRunning.reopenAppIfNeeded(
            environment: environment, helperPath: "/Applications/Meeting Archive.app/Contents/Helpers/meeting-archive-mcp"))
    }

    @Test func keepRunningIsOnUntilTurnedOffAndAQuitIsRemembered() throws {
        let suite = "ma-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        #expect(settings.keepRunning && !settings.quitByUser)
        settings.keepRunning = false
        settings.quitByUser = true
        #expect(!AppSettings(defaults: defaults).keepRunning && AppSettings(defaults: defaults).quitByUser)
    }
}
