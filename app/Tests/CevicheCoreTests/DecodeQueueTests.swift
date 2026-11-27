import XCTest
@testable import CevicheCore

final class DecodeQueueTests: XCTestCase {
    func testAtMostTwoAtOnceAndEveryIndexOnce() {
        let lock = NSLock()
        var active = 0, peak = 0, visited: [Int] = []
        DecodeQueue.forEach(31) { i in
            lock.withLock { active += 1; peak = max(peak, active); visited.append(i) }
            Thread.sleep(forTimeInterval: 0.001)
            lock.withLock { active -= 1 }
        }
        XCTAssertEqual(visited.sorted(), Array(0..<31))
        XCTAssertLessThanOrEqual(peak, DecodeQueue.width)
        DecodeQueue.forEach(0) { _ in XCTFail("Nothing to decode") }
    }
}
