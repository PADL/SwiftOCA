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

import Foundation
@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
@preconcurrency import XCTest

/// Something that a command waits for until it is let go.
@OcaDevice
private final class Hold {
  private(set) var isHolding = false
  private var held: CheckedContinuation<(), Never>?

  func hold() async {
    isHolding = true
    await withCheckedContinuation { held = $0 }
  }

  func letGo() {
    held?.resume()
    held = nil
  }
}

/// A gain whose first setting is not carried out until it is let go.
private final class HeldGain: SwiftOCADevice.OcaGain {
  static let setGain = OcaMethodID("4.2")

  let hold = Hold()
  private(set) var values = [OcaDB]()

  override func handleCommand(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async throws -> Ocp1Response {
    if command.methodID == Self.setGain {
      if !hold.isHolding { await hold.hold() }
      try values.append(Self.decodeCommand(command))
    }
    return try await super.handleCommand(command, from: controller)
  }
}

/// A firmware manager that installs an image until the update is ended.
private final class InstallingFirmwareManager: SwiftOCADevice.OcaFirmwareManager {
  let installing = Hold()
  private(set) var installEnded = false

  override func endActiveImageUpdate(from controller: any OcaController) async throws {
    await installing.hold()
    installEnded = true
  }

  override func endUpdateProcess(from controller: any OcaController) async throws {
    installing.letGo()
  }
}

private actor ExpiryDelegate: OcaDeviceEventDelegate {
  private(set) var hasExpired = false

  func onEvent(_ event: OcaEvent, parameters: OcaEventParameters) async {}
  func onControllerExpiry(_ controller: any OcaController) async { hasExpired = true }
}

private extension OcaLocalController {
  func expectKeepAlives(every interval: Duration) {
    lastMessageReceivedTime = .now
    heartbeatTime = interval
    heartbeatTimeDidChange(from: .zero)
  }
}

/// A controller's commands are carried out in the order that they came.
@OcaDevice
final class CommandOrderTests: XCTestCase {
  private struct Harness {
    let device: OcaDevice
    let gain: HeldGain
    let endpoint: OcaLocalDeviceEndpoint
    let controller: OcaLocalController
    let tasks: [Task<(), Never>]

    /// Hands the device a PDU, returning once it has been taken: `OcaLocalConnection` does
    /// not keep the order of its own writes.
    func deliver(_ messages: Ocp1Message..., type: OcaMessageType = .ocaCmd) async throws {
      let pdu = try OcaConnection.encodeOcp1MessagePdu(messages, type: type)
      await endpoint.deliver(request: pdu)
    }

    func stop() { tasks.forEach { $0.cancel() } }
  }

  private func makeHarness(readingResponses: Bool = true) async throws -> Harness {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let gain = try await HeldGain(role: "Gain", deviceDelegate: device)
    let endpoint = try await OcaLocalDeviceEndpoint(device: device)
    let controllers = await endpoint.controllers
    let controller = try XCTUnwrap(controllers.first as? OcaLocalController)
    return Harness(device: device, gain: gain, endpoint: endpoint, controller: controller, tasks: [
      Task { try? await endpoint.run() },
      Task { if readingResponses { for await _ in endpoint.responses {} } },
    ])
  }

  private func command(
    _ methodID: OcaMethodID,
    _ parameters: some Encodable = SwiftOCA.OcaRoot.Placeholder(),
    on object: SwiftOCADevice.OcaRoot
  ) throws -> Ocp1Command {
    try Ocp1Command(
      targetONo: object.objectNumber,
      methodID: methodID,
      parameters: OcaParameters(encoding: parameters, format: .ocp1)
    )
  }

  private func assertEventually(
    _ message: String,
    line: UInt = #line,
    _ condition: @escaping @OcaDevice () async -> Bool
  ) async {
    let held = await waitUntil { await condition() }
    XCTAssertTrue(held, message, line: line)
  }

  func testCommandsAreCarriedOutInOrder() async throws {
    let h = try await makeHarness()
    defer { h.stop() }
    let mute = try await SwiftOCADevice.OcaMute(role: "Mute", deviceDelegate: h.device)
    XCTAssertEqual(mute.state, .muted)

    try await h.deliver(command(HeldGain.setGain, OcaDB(-1), on: h.gain))
    await assertEventually("the first command did not arrive") { h.gain.hold.isHolding }
    try await h.deliver(
      command(HeldGain.setGain, OcaDB(-2), on: h.gain),
      command(HeldGain.setGain, OcaDB(-3), on: h.gain)
    )
    try await h.deliver(command(HeldGain.setGain, OcaDB(-4), on: h.gain))
    try await h.deliver(command("4.2", OcaMuteState.unmuted, on: mute))

    // time for the later ones to overtake it
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(h.gain.values, [])
    XCTAssertEqual(mute.state, .muted)
    h.gain.hold.letGo()
    await assertEventually("not every command was carried out") { mute.state == .unmuted }
    XCTAssertEqual(h.gain.values, [-1, -2, -3, -4])
  }

  func testACommandSentWithOneToTheLockManagerStaysInOrder() async throws {
    let h = try await makeHarness()
    defer { h.stop() }
    let lockManager = try await SwiftOCADevice.OcaLockManager(deviceDelegate: h.device)
    try await h.deliver(command(HeldGain.setGain, OcaDB(-1), on: h.gain))
    await assertEventually("the first command did not arrive") { h.gain.hold.isHolding }
    try await h.deliver(
      command(HeldGain.setGain, OcaDB(-2), on: h.gain),
      command(
        SwiftOCA.OcaLockManager.Methods.abortWaits.methodID,
        h.gain.objectNumber,
        on: lockManager
      )
    )

    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(h.gain.values, [])
    h.gain.hold.letGo()
    await assertEventually("not every command was carried out") { h.gain.values.count == 2 }
    XCTAssertEqual(h.gain.values, [-1, -2])
  }

  func testCommandsStayInOrderWhenTheConnectionIsCancelled() async throws {
    let h = try await makeHarness()
    try await h.deliver(command(HeldGain.setGain, OcaDB(-1), on: h.gain))
    await assertEventually("the first command did not arrive") { h.gain.hold.isHolding }
    try await h.deliver(command(HeldGain.setGain, OcaDB(-2), on: h.gain))
    try await h.deliver(command(HeldGain.setGain, OcaDB(-3), on: h.gain))

    h.stop()
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(h.gain.values, [])
    h.gain.hold.letGo()
    await assertEventually("not every command was carried out") { h.gain.values.count == 3 }
    XCTAssertEqual(h.gain.values, [-1, -2, -3])
  }

  /// Its keepalives, and its later commands, are still received.
  func testASlowCommandExpiresItsControllerOnlyOnceSilent() async throws {
    let h = try await makeHarness()
    defer { h.stop() }
    let delegate = ExpiryDelegate()
    await h.device.setEventDelegate(delegate)

    let interval = Duration.milliseconds(50)
    await h.controller.expectKeepAlives(every: interval)
    try await h.deliver(command(HeldGain.setGain, OcaDB(-1), on: h.gain))
    await assertEventually("the command did not arrive") { h.gain.hold.isHolding }
    // it would expire after three intervals of silence
    for _ in 0..<8 {
      try await h.deliver(Ocp1KeepAlive.keepAlive(interval: interval), type: .ocaKeepAlive)
      try await Task.sleep(for: interval)
    }
    for _ in 0..<8 {
      try await h.deliver(command(HeldGain.setGain, OcaDB(-2), on: h.gain))
      try await Task.sleep(for: interval)
    }
    let hasExpired = await delegate.hasExpired
    XCTAssertFalse(hasExpired, "expired while it was sending")

    await assertEventually("not expired once silent") { await delegate.hasExpired }
    XCTAssertEqual(h.gain.values, [], "the command was still to be carried out")
    h.gain.hold.letGo()
  }

  func testRequestsAreTakenBeforeTheirResponsesAreRead() async throws {
    let h = try await makeHarness(readingResponses: false)
    defer { h.stop() }
    let taken = Hold()
    Task {
      for value in [OcaDB(-1), -2] {
        try await h.deliver(
          command(HeldGain.setGain, value, on: h.gain),
          type: .ocaCmdRrq
        )
      }
      await taken.hold()
    }
    await assertEventually("the first command did not arrive") { h.gain.hold.isHolding }
    h.gain.hold.letGo()
    await assertEventually("the second waited for the first's response") { taken.isHolding }
    taken.letGo()
    await assertEventually("the second was not carried out") { h.gain.values.count == 2 }
    var responses = h.endpoint.responses.makeAsyncIterator()
    for _ in 0..<2 { _ = await responses.next() }
    XCTAssertEqual(h.gain.values, [-1, -2])
  }

  func testAWaitForALockCanBeAborted() async throws {
    let h = try await makeHarness()
    defer { h.stop() }
    let lockManager = try await SwiftOCADevice.OcaLockManager(deviceDelegate: h.device)
    try await h.gain.setLockNoReadWrite(from: ProbeController(protocol: .ocp1))

    let wait = SwiftOCA.OcaLockManager.LockWaitParameters(
      target: h.gain.objectNumber,
      type: .lockNoReadWrite,
      timeout: 30
    )
    let methods = SwiftOCA.OcaLockManager.Methods.self
    try await h.deliver(command(methods.lockWait.methodID, wait, on: lockManager))
    await assertEventually("the wait did not begin") { lockManager.lockWaiterCount == 1 }
    try await h.deliver(
      command(methods.abortWaits.methodID, h.gain.objectNumber, on: lockManager)
    )
    await assertEventually("the wait was not aborted") { lockManager.lockWaiterCount == 0 }
  }

  func testAFirmwareUpdateCanBeAborted() async throws {
    let h = try await makeHarness()
    defer { h.stop() }
    let manager = try await InstallingFirmwareManager(deviceDelegate: h.device)
    let methods = SwiftOCA.OcaFirmwareManager.Methods.self

    try await h.deliver(command(methods.endActiveImageUpdate.methodID, on: manager))
    await assertEventually("the install did not begin") { manager.installing.isHolding }
    try await h.deliver(command(methods.endUpdateProcess.methodID, on: manager))
    await assertEventually("the install was not aborted") { manager.installEnded }
  }
}
