import XCTest
@testable import Hangar

final class PhoneSnapshotTests: XCTestCase {
    private let t = Date(timeIntervalSince1970: 1_700_000_000)

    func testRoundTrip() throws {
        var s = PhoneSnapshot(taken: t, warning: "x")
        s.macs = [.init(name: "mac-mini", reachable: false, notes: ["Mac swap 80% full"])]
        s.queue = [.init(title: "CI · web #1", job: "test", since: t)]
        XCTAssertEqual(try PhoneSnapshot.decode(s.encoded()), s)
    }

    func testRefusesANewerFormat() throws {
        var s = PhoneSnapshot(taken: t)
        s.version = PhoneSnapshot.currentVersion + 1
        XCTAssertThrowsError(try PhoneSnapshot.decode(s.encoded())) { XCTAssertTrue($0 is PhoneSnapshot.ReadError) }
    }

    func testStaleAfterThreeMinutes() {
        let s = PhoneSnapshot(taken: t)
        XCTAssertFalse(s.isStale(now: t.addingTimeInterval(180)))
        XCTAssertTrue(s.isStale(now: t.addingTimeInterval(181)))
    }

    func testWritesAChangeAfterThirtySecondsAndTheSameAfterAMinute() {
        let first = PhoneSnapshot(taken: t)
        func next(_ after: TimeInterval, warning: String? = nil) -> PhoneSnapshot { PhoneSnapshot(taken: t.addingTimeInterval(after), warning: warning) }
        XCTAssertTrue(PhoneShare.due(first, after: nil))
        XCTAssertFalse(PhoneShare.due(next(29, warning: "new"), after: first))
        XCTAssertTrue(PhoneShare.due(next(30, warning: "new"), after: first))
        XCTAssertFalse(PhoneShare.due(next(59), after: first))
        XCTAssertTrue(PhoneShare.due(next(60), after: first))
    }

    @MainActor
    func testReadingCarriesWhatTheWindowShows() async {
        let store = MonitorStore(backend: DemoBackend(scenario: .unreachable))
        store.recordHistory = false
        await store.refresh()
        await store.refresh()
        let s = store.phoneSnapshot(now: Date())
        XCTAssertEqual(s.runners.count, store.runners.count + store.onDemand.count)
        XCTAssertEqual(s.queue.count, store.queue.count)
        XCTAssertFalse(s.macs.isEmpty)
        XCTAssertEqual(s.macs.contains { !$0.reachable }, !store.unreachable.isEmpty)
    }
}
