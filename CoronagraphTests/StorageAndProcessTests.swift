import Foundation
import XCTest

final class StorageAndProcessTests: XCTestCase {
    func testOnlyChosenPathIsCountedAndTargetsBehindLinksAreNotScanned() throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let selected = fixture.appending(path: "selected", directoryHint: .isDirectory)
        let sibling = fixture.appending(path: "other", directoryHint: .isDirectory)
        try fm.createDirectory(at: selected, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
        let local = selected.appending(path: "local")
        try Data(repeating: 0x41, count: 96 * 1024).write(to: local)
        try Data(repeating: 0x72, count: 192 * 1024).write(to: sibling.appending(path: "protected"))
        try fm.linkItem(at: local, to: selected.appending(path: "hardlink"))
        try fm.createSymbolicLink(at: selected.appending(path: "escape"), withDestinationURL: sibling)
        let direct = StoragePathInspection.measure(local)
        let measured = StoragePathInspection.measure(selected)
        XCTAssertGreaterThan(direct.allocatedBytes, 0)
        XCTAssertEqual(measured.allocatedBytes, direct.allocatedBytes)
        XCTAssertTrue(measured.isAvailable)
        XCTAssertTrue(measured.isPartial)
        XCTAssertEqual(StoragePathInspection.measure(selected.appending(path: "escape")).allocatedBytes, 0)
        XCTAssertFalse(StoragePathInspection.measure(fixture.appending(path: "missing")).isAvailable)
        let siblingSize = try sibling.appending(path: "protected").resourceValues(forKeys: [.fileSizeKey]).fileSize
        XCTAssertEqual(siblingSize, 192 * 1024)
    }

    func testPathScanBudgetReportsPartialWithoutChangingFiles() throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: fixture) }
        for index in 0..<5 { try Data([42]).write(to: fixture.appending(path: String(index))) }
        let measured = StoragePathInspection.measure(fixture, entryLimit: 1)
        XCTAssertTrue(measured.isPartial)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: fixture.path).count, 5)
    }

    func testProcessControlNeverDispatchesForRootSystemSelfForeignUserOrReusedPID() {
        let policy = LiveProcessControl.Policy(user: 501, monitor: 42, home: "/Users/tester",
                                              ownBundle: "/Applications/Coronagraph.app")
        let good = fixture()
        let blocked = [
            fixture(pid: 1), fixture(pid: 42), fixture(uid: 0), fixture(uid: 502), fixture(realUID: 502),
            fixture(exec: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"),
            fixture(exec: "/Applications/Coronagraph.app/Contents/MacOS/Coronagraph"),
            fixture(exec: "/Users/tester/Library/Input Methods/Typing.app/Contents/MacOS/Input"),
            fixture(exec: "/Applications/Test.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"),
            fixture(exec: "/Users/tester-imposter/bin/worker")
        ]
        for target in blocked {
            XCTAssertThrowsError(try LiveProcessControl.request(.forceQuit, for: target, under: policy,
                lookup: { _ in target }, dispatch: { _, _ in XCTFail("Must not dispatch"); return true }))
        }
        for replacement in [nil, fixture(start: 99), fixture(exec: "/opt/homebrew/bin/replacement")] {
            XCTAssertThrowsError(try LiveProcessControl.request(.forceQuit, for: good, under: policy,
                lookup: { _ in replacement }, dispatch: { _, _ in XCTFail("Stale process dispatched"); return true }))
        }
    }

    func testSafeProcessRequestsPreserveUserChoiceAndReportRefusal() throws {
        let policy = LiveProcessControl.Policy(user: 501, monitor: 42, home: "/Users/tester",
                                              ownBundle: "/Applications/Coronagraph.app")
        let target = fixture()
        var seen: [LiveProcessControl.Request] = []
        try LiveProcessControl.request(.quit, for: target, under: policy, lookup: { pid in
            XCTAssertEqual(pid, target.pid)
            return target
        }, dispatch: { action, row in seen.append(action); XCTAssertEqual(row, target); return true })
        XCTAssertThrowsError(try LiveProcessControl.request(.forceQuit, for: target, under: policy,
            lookup: { _ in target }, dispatch: { action, _ in seen.append(action); return false })) {
            XCTAssertEqual($0 as? LiveProcessControl.Failure, .refused)
        }
        XCTAssertEqual(seen, [.quit, .forceQuit])
    }

    private func fixture(pid: Int32 = 800, uid: UInt32 = 501, realUID: UInt32 = 501, start: UInt64 = 70,
                         exec: String = "/Applications/Test.app/Contents/MacOS/Test") -> LiveProcessIdentity {
        .init(pid: pid, uid: uid, realUID: realUID, startSeconds: start, startMicroseconds: 12, executable: exec)
    }
}
