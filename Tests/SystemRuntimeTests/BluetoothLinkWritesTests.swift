import Foundation
import XCTest

@testable import SystemRuntime

/// 用对象代替 CoreBluetooth 的外设和特征；不接蓝牙、不读设备标识。模拟适配器串行队列收到回调的次序。
final class BluetoothLinkWritesTests: XCTestCase {
    private final class Endpoint {}
    private final class Results: @unchecked Sendable {
        var all = [Bool]()
        func complete(_ sent: Bool) { all.append(sent) }
    }

    func testReadinessFromTheTimedOutPeripheralCannotSpendTheNextWrite() throws {
        let old = Endpoint()
        let current = Endpoint()
        let channel = Endpoint()
        let results = Results()
        var writes = BluetoothLinkWrites()
        let piece = Data([7])
        writes.wait(for: current, on: channel, held: piece, done: results.complete)
        XCTAssertNil(writes.takeReady(from: old, on: channel))
        XCTAssertFalse(writes.expectsReply(from: old, on: channel))
        XCTAssertFalse(writes.expectsReply(from: current, on: channel), "等的是可写，不是回执")
        XCTAssertTrue(writes.busy)
        XCTAssertTrue(results.all.isEmpty)
        let ready = try XCTUnwrap(writes.takeReady(from: current, on: channel))
        XCTAssertEqual(ready.chunk, piece)
        ready.done(true)
        XCTAssertNil(writes.takeReady(from: current, on: channel))
        XCTAssertNil(writes.clear())
        XCTAssertEqual(results.all, [true])
    }

    func testOnlyTheExpectedReplyOrCloseCanFinishAPendingWriteOnce() {
        let old = Endpoint()
        let current = Endpoint()
        let channel = Endpoint()
        let wrong = Endpoint()
        let results = Results()
        var writes = BluetoothLinkWrites()
        writes.wait(for: current, on: channel, done: results.complete)
        XCTAssertFalse(writes.expectsReply(from: old, on: wrong))
        XCTAssertFalse(writes.expectsReply(from: current, on: wrong))
        XCTAssertNil(writes.takeReady(from: current, on: channel))
        XCTAssertTrue(writes.expectsReply(from: current, on: channel))
        writes.clear()?(true)
        XCTAssertFalse(writes.expectsReply(from: current, on: channel))
        writes.wait(for: current, on: channel, held: Data([8]), done: results.complete)
        writes.clear()?(false)
        XCTAssertNil(writes.takeReady(from: current, on: channel))
        writes.clear()?(false)
        XCTAssertFalse(writes.busy)
        XCTAssertEqual(results.all, [true, false])
    }
}
