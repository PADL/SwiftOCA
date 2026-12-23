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

#if (os(macOS) || os(iOS) || os(Linux)) && NonEmbeddedBuild

import FlyingFox
import FlyingSocks
import Foundation
@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
@preconcurrency import XCTest

private func localhostAddress(port: UInt16) -> Data {
  var addr = sockaddr_in()
  addr.sin_family = sa_family_t(AF_INET)
  addr.sin_port = port.bigEndian
  addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
  #if canImport(Darwin)
  addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  #endif
  return withUnsafeBytes(of: addr) { Data($0) }
}

/// An OCP.1 WebSocket endpoint on an OS-assigned port, listening.
private func makeWSEndpoint(
  device: OcaDevice
) async throws -> (OcaFlyingFoxDeviceEndpoint, Task<(), Error>, UInt16) {
  let endpoint = try await OcaFlyingFoxDeviceEndpoint(
    address: localhostAddress(port: 0),
    device: device,
    controlProtocols: [.ocp1]
  )
  let endpointTask = Task { try await endpoint.run() }
  try await endpoint.waitUntilListening()
  let listeningPort = await endpoint.listeningPort
  let port = try XCTUnwrap(listeningPort)
  return (endpoint, endpointTask, port)
}

private let event = OcaEvent(emitterONo: 4242, eventID: OcaEventID(defLevel: 1, eventIndex: 1))

/// Enough per notification to fill the loopback socket buffers within a few sends.
private let largeParameters = Data(count: 64 * 1024)

/// More of those than the socket buffers and the write backlog budget hold.
private let maximumSends = 1000

/// Raises `count` large notifications of the event, each ending in its index.
private func notify(_ device: OcaDevice, count: Int) async throws {
  for index in 0..<count {
    var parameters = largeParameters
    parameters[parameters.count - 1] = UInt8(index)
    try await device.notifySubscribers(event, parameters: parameters)
  }
}

private actor Sends {
  private(set) var count = 0

  func didSend() {
    count += 1
  }
}

final class WebSocketBoundsTests: XCTestCase {
  /// The endpoint's one controller, once the upgrade has made it.
  private func firstController(
    of endpoint: OcaFlyingFoxDeviceEndpoint
  ) async throws -> OcaController {
    _ = await waitUntil { await !endpoint.controllers.isEmpty }
    let controllers = await endpoint.controllers
    return try XCTUnwrap(controllers.first)
  }

  private func subscribe(_ controller: OcaController, on device: OcaDevice) async throws {
    let manager = await device.subscriptionManager
    let subscriptionManager = try XCTUnwrap(manager)
    try await subscriptionManager.addSubscription(.subscription2(OcaSubscription2(
      event: event,
      notificationDeliveryMode: .normal,
      destinationInformation: OcaNetworkAddress()
    )), for: controller)
  }

  /// A subscribed peer that stops reading is held in its socket, not in memory, and is
  /// expired by the write backlog budget (`OcaMaximumWriteBacklogBytes`) while still
  /// connected, with no notification having waited on it.
  func testPeerThatStopsReadingIsExpiredByTheBacklogBudget() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let (endpoint, endpointTask, port) = try await makeWSEndpoint(device: device)
    defer { endpointTask.cancel() }

    let webSocket = try await RawWebSocket(port: port, protocols: ["AES70-OCP.1"])
    let controller = try await firstController(of: endpoint)
    try await subscribe(controller, on: device)

    var sent = 0
    var longestWait = Duration.zero
    // a limit, so that a peer that isn't expired costs a failure and not all of memory
    while sent < maximumSends, await !endpoint.controllers.isEmpty {
      let started = ContinuousClock.now
      try await device.notifySubscribers(event, parameters: largeParameters)
      longestWait = max(longestWait, ContinuousClock.now - started)
      sent += 1
    }
    let isExpired = await waitUntil { await endpoint.controllers.isEmpty }
    XCTAssertTrue(isExpired, "the peer was not expired after \(sent) notifications")
    XCTAssertGreaterThan(sent, 8, "the peer was expired before the budget was reached")
    XCTAssertLessThan(longestWait, .seconds(1), "a notification waited \(longestWait) on the peer")
    try? await webSocket.socket.close()
  }

  /// A reply waiting on a peer that has stopped reading ends when its connection does, and
  /// doesn't keep the controller.
  func testAWaitingReplyEndsWithTheConnection() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let (endpoint, endpointTask, port) = try await makeWSEndpoint(device: device)
    defer { endpointTask.cancel() }

    let webSocket = try await RawWebSocket(port: port, protocols: ["AES70-OCP.1"])
    let first = try await firstController(of: endpoint)
    let controller = try XCTUnwrap(first as? OcaFlyingFoxController)
    let sends = Sends()
    let sending = Task {
      for _ in 0..<maximumSends {
        try await controller.sendOcp1EncodedData(largeParameters)
        await sends.didSend()
      }
    }
    // the kernel's buffers take some, and then it waits
    var last = -1
    while await sends.count != last {
      last = await sends.count
      try await Task.sleep(for: .milliseconds(300))
    }
    let count = await sends.count
    XCTAssertGreaterThan(count, 0)
    XCTAssertLessThan(count, maximumSends, "sends returned with the peer not reading")
    try await webSocket.send(opcode: 0x2, getDeviceNamePdu(handle: 1))
    try await Task.sleep(for: .milliseconds(100))

    try await webSocket.socket.close()
    let isRemoved = await waitUntil { await endpoint.controllers.isEmpty }
    XCTAssertTrue(isRemoved, "the controller outlived its connection")
    // a send that never ends would hang the test
    if isRemoved { try await sending.value }
  }

  /// Notifications are not dropped for a peer that falls behind: every one arrives, in
  /// order, once it reads again, though together they are more than its socket holds (and
  /// less than the write backlog budget, which would expire it).
  func testPeerThatFallsBehindMissesNothing() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let (endpoint, endpointTask, port) = try await makeWSEndpoint(device: device)
    defer { endpointTask.cancel() }

    let webSocket = try await RawWebSocket(port: port, protocols: ["AES70-OCP.1"])
    let controller = try await firstController(of: endpoint)
    try await subscribe(controller, on: device)

    let count = 10
    let notifier = Task { try await notify(device, count: count) }
    try await Task.sleep(for: .milliseconds(200))

    var received = [UInt8]()
    let reader = OcaControlProtocol.ocp1.makeReader(
      preservesPduBoundaries: false,
      maximumPduSize: OcaControlProtocol.defaultMaximumPduSize
    )
    while received.count < count {
      let pdu = try await reader.nextPdu { _, _ in
        let (opcode, payload) = try await webSocket.receiveMessage()
        XCTAssertEqual(opcode, 0x2)
        return Data(payload)
      }
      let (messageType, messages) = try OcaControlProtocol.ocp1.decodePdu(pdu)
      XCTAssertEqual(messageType, .ocaNtf2)
      for case let notification as Ocp1Notification2 in messages {
        XCTAssertEqual(notification.data.count, largeParameters.count)
        received.append(try XCTUnwrap(notification.data.last))
      }
    }
    try await notifier.value
    XCTAssertEqual(received, (0..<count).map { UInt8($0) })
    await webSocket.close()
  }

  /// Commands are read only as fast as they are handled, so a peer that sends many at once
  /// and only then reads still gets every response.
  func testPipelinedCommandsAreAllAnswered() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let (_, endpointTask, port) = try await makeWSEndpoint(device: device)
    defer { endpointTask.cancel() }

    let webSocket = try await RawWebSocket(port: port, protocols: ["AES70-OCP.1"])
    let handles = Set<OcaUint32>(1...200)
    for handle in handles.sorted() {
      try await webSocket.send(opcode: 0x2, getDeviceNamePdu(handle: handle))
    }
    let responses = try await webSocket.ocp1Responses(for: handles)
    XCTAssertEqual(responses.count, handles.count)
    XCTAssertTrue(responses.values.allSatisfy { $0.statusCode == .ok })
    await webSocket.close()
  }
}

#endif
