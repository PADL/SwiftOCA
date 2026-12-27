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

  func testACallbackIsGivenNotificationsInOrder() async throws {
    let event = try await makeEvent(9001)
    let sent = [UInt8](0..<200)
    let received = Mutex([UInt8]())
    let isComplete = expectation(description: "every notification has been received")
    isComplete.expectedFulfillmentCount = sent.count
    _ = try await connection.addSubscription(event: event) { _, data in
      // others would overtake these, were it called again before it had returned
      if data[0] < 3 { try? await Task.sleep(for: .milliseconds(10)) }
      received.withLock { $0.append(data[0]) }
      isComplete.fulfill()
    }

    for value in sent {
      try await device.notifySubscribers(event, parameters: Data([value]))
    }

    await fulfillment(of: [isComplete], timeout: 5)
    XCTAssertEqual(received.withLock { $0 }, sent)
  }

  /// The first callback ends only when the second subscription's has been called.
  func testASlowCallbackDoesNotHoldUpOtherSubscriptions() async throws {
    let (slow, quick) = try await (makeEvent(9011), makeEvent(9012))
    let (gate, gateContinuation) = AsyncStream<()>.makeStream()
    let hasFinished = expectation(description: "the slow callback has finished")
    _ = try await connection.addSubscription(event: slow) { _, _ in
      for await _ in gate { break }
      hasFinished.fulfill()
    }
    _ = try await connection.addSubscription(event: quick) { _, _ in gateContinuation.yield() }

    try await device.notifySubscribers(slow, parameters: Data([0]))
    try await device.notifySubscribers(quick, parameters: Data([0]))

    await fulfillment(of: [hasFinished], timeout: 5)
  }

  func testACallbackCanSendCommands() async throws {
    let event = try await makeEvent(9021)
    let isAnswered = expectation(description: "every command has been answered")
    isAnswered.expectedFulfillmentCount = 3
    let rootBlock = await connection.rootBlock
    _ = try await connection.addSubscription(event: event) { _, _ in
      _ = try await rootBlock.$role._getValue(rootBlock, flags: [])
      isAnswered.fulfill()
    }

    for _ in 0..<3 { try await device.notifySubscribers(event, parameters: Data([0])) }

    await fulfillment(of: [isAnswered], timeout: 5)
  }

  func testACallbackIsNotCalledOnceItsSubscriptionIsRemoved() async throws {
    try await assertNoMoreCalls { try await $0.removeSubscription($1) }
  }

  func testACallbackIsNotCalledOnceTheConnectionIsClosed() async throws {
    try await assertNoMoreCalls { connection, _ in try await connection.disconnect() }
  }

  /// Has `end` end a subscription whose callback is held at the first of five notifications.
  private func assertNoMoreCalls(
    after end: (OcaConnection, OcaConnection.SubscriptionCancellable) async throws -> ()
  ) async throws {
    let event = try await makeEvent(9031)
    let (gate, gateContinuation) = AsyncStream<()>.makeStream()
    let calls = Mutex(0)
    let subscription = try await connection.addSubscription(event: event) { _, _ in
      calls.withLock { $0 += 1 }
      for await _ in gate { break }
    }
    for _ in 0..<5 { try await device.notifySubscribers(event, parameters: Data([0])) }
    // the device answers after what it has sent before, so all five have come
    let rootBlock = await connection.rootBlock
    _ = try await rootBlock.$role._getValue(rootBlock, flags: [])

    try await end(connection, subscription)
    gateContinuation.finish()
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(calls.withLock { $0 }, 1)
  }
}
#endif
