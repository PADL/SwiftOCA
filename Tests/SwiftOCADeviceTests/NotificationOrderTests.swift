//
// Copyright (c) 2026 PADL Software Pty Ltd
//
// Licensed under the Apache License, Version 2.0 (the License);
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an 'AS IS' BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

#if NonEmbeddedBuild
import Foundation
@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
import Synchronization
@preconcurrency import XCTest

/// A subscription's callback is given its notifications one at a time, in the order that
/// they came, and does not hold up those of other subscriptions.
final class NotificationOrderTests: XCTestCase {
  private var device: OcaDevice!
  private var connection: OcaLocalConnection!
  private var endpointTask: Task<(), Never>!

  override func setUp() async throws {
    device = OcaDevice()
    try await device.initializeDefaultObjects()
    let endpoint = try await OcaLocalDeviceEndpoint(device: device)
    endpointTask = Task { do { try await endpoint.run() } catch {} }
    connection = await OcaLocalConnection(endpoint)
    try await connection.connect()
  }

  override func tearDown() async throws {
    try? await connection.disconnect()
    endpointTask.cancel()
  }

  private func makeEvent(_ emitterONo: OcaONo) async throws -> OcaEvent {
    _ = try await SwiftOCADevice.OcaRoot(
      objectNumber: emitterONo,
      deviceDelegate: device,
      addToRootBlock: false
    )
    return OcaEvent(emitterONo: emitterONo, eventID: OcaEventID(defLevel: 2, eventIndex: 1))
  }

  private func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
  }

  func testACallbackIsGivenNotificationsInOrder() async throws {
    let event = try await makeEvent(9001)
    let received = Mutex([UInt8]())
    let running = Mutex(0)
    _ = try await connection.addSubscription(event: event) { _, data in
      XCTAssertEqual(running.withLock { $0 += 1; return $0 }, 1, "two at once")
      // the earlier it is, the longer it takes
      if data[0] < 3 { try? await Task.sleep(for: .milliseconds(10)) }
      received.withLock { $0.append(data[0]) }
      running.withLock { $0 -= 1 }
    }

    let sent = [UInt8](0..<200)
    for value in sent {
      try await device.notifySubscribers(event, parameters: Data([value]))
    }

    let isComplete = await eventually { received.withLock { $0.count } == sent.count }
    XCTAssertTrue(isComplete)
    XCTAssertEqual(received.withLock { $0 }, sent)
  }

  /// The first callback ends only when the second subscription's has been called.
  func testASlowCallbackDoesNotHoldUpOtherSubscriptions() async throws {
    let (slow, quick) = try await (makeEvent(9011), makeEvent(9012))
    let (gate, gateContinuation) = AsyncStream<()>.makeStream()
    let hasFinished = Mutex(false)
    _ = try await connection.addSubscription(event: slow) { _, _ in
      for await _ in gate { break }
      hasFinished.withLock { $0 = true }
    }
    _ = try await connection.addSubscription(event: quick) { _, _ in gateContinuation.yield() }

    try await device.notifySubscribers(slow, parameters: Data([0]))
    try await device.notifySubscribers(quick, parameters: Data([0]))

    let isComplete = await eventually { hasFinished.withLock { $0 } }
    XCTAssertTrue(isComplete)
  }

  func testACallbackCanSendCommands() async throws {
    let event = try await makeEvent(9021)
    let roles = Mutex([String]())
    let rootBlock = await connection.rootBlock
    _ = try await connection.addSubscription(event: event) { _, _ in
      let role = try await rootBlock.$role._getValue(rootBlock, flags: [])
      roles.withLock { $0.append(role) }
    }

    for _ in 0..<3 { try await device.notifySubscribers(event, parameters: Data([0])) }

    let isComplete = await eventually { roles.withLock { $0.count } == 3 }
    XCTAssertTrue(isComplete)
  }

  func testACallbackIsNotCalledOnceItsSubscriptionIsRemoved() async throws {
    let event = try await makeEvent(9031)
    let (gate, gateContinuation) = AsyncStream<()>.makeStream()
    let calls = Mutex(0)
    let subscription = try await connection.addSubscription(event: event) { _, _ in
      calls.withLock { $0 += 1 }
      for await _ in gate { break }
    }
    for _ in 0..<5 { try await device.notifySubscribers(event, parameters: Data([0])) }
    let isCalled = await eventually { calls.withLock { $0 } > 0 }
    XCTAssertTrue(isCalled)
    // the device answers after what it has sent before, so all five have come
    try await connection.removeSubscription(subscription)
    gateContinuation.finish()

    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(calls.withLock { $0 }, 1)
  }
}
#endif
