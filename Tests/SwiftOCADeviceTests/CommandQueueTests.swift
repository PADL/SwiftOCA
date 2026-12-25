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

/// A gain whose first setting is not carried out until it is let go.
private final class HeldGain: SwiftOCADevice.OcaGain {
  static let setGain = OcaMethodID("4.2")

  private(set) var values = [OcaDB]()
  private(set) var isHolding = false
  private var held: CheckedContinuation<(), Never>?

  func letGo() {
    held?.resume()
    held = nil
  }

  override func handleCommand(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async throws -> Ocp1Response {
    if command.methodID == Self.setGain {
      if !isHolding {
        isHolding = true
        await withCheckedContinuation { held = $0 }
      }
      try values.append(Self.decodeCommand(command))
    }
    return try await super.handleCommand(command, from: controller)
  }
}

private actor LockHolder: OcaController {
  nonisolated let flags: OcaControllerFlags = [.supportsLocking]

  func sendMessages(_ messages: [Ocp1Message], type messageType: OcaMessageType) async throws {}
}

/// A controller's commands to an object are carried out in the order that they came, though
/// their PDUs are handled at the same time.
@OcaDevice
final class CommandQueueTests: XCTestCase {
  private struct Harness {
    let device: OcaDevice
    let gain: HeldGain
    let endpoint: OcaLocalDeviceEndpoint
    let endpointTask: Task<(), Never>

    /// Hands the device a PDU, returning once it has been taken: `OcaLocalConnection` does
    /// not keep the order of its own writes.
    func deliver(_ commands: Ocp1Command...) async throws {
      let pdu = try Ocp1Connection.encodeOcp1MessagePdu(commands, type: .ocaCmd)
      await endpoint.deliver(request: pdu)
    }
  }

  private func makeHarness() async throws -> Harness {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let gain = try await HeldGain(role: "Gain", deviceDelegate: device)
    let endpoint = try await OcaLocalDeviceEndpoint(device: device)
    let endpointTask = Task { do { try await endpoint.run() } catch {} }
    return Harness(device: device, gain: gain, endpoint: endpoint, endpointTask: endpointTask)
  }

  private func command(
    _ methodID: OcaMethodID,
    _ parameters: some Encodable,
    on object: SwiftOCADevice.OcaRoot
  ) throws -> Ocp1Command {
    try Ocp1Command(
      handle: 1,
      targetONo: object.objectNumber,
      methodID: methodID,
      parameters: OcaParameters(
        parameterCount: _ocp1ParameterCount(value: parameters),
        parameterData: Ocp1Encoder().encode(parameters)
      )
    )
  }

  private func assertEventually(
    _ message: String,
    line: UInt = #line,
    _ condition: @escaping @OcaDevice () -> Bool
  ) async {
    let held = await waitUntil { await condition() }
    XCTAssertTrue(held, message, line: line)
  }

  func testCommandsToAnObjectAreCarriedOutInOrder() async throws {
    let h = try await makeHarness()
    defer { h.endpointTask.cancel() }

    try await h.deliver(command(HeldGain.setGain, OcaDB(-1), on: h.gain))
    await assertEventually("the first command did not arrive") { h.gain.isHolding }
    try await h.deliver(
      command(HeldGain.setGain, OcaDB(-2), on: h.gain),
      command(HeldGain.setGain, OcaDB(-3), on: h.gain)
    )
    try await h.deliver(command(HeldGain.setGain, OcaDB(-4), on: h.gain))

    // time for the later ones to overtake it
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(h.gain.values, [])
    h.gain.letGo()
    await assertEventually("not every command was carried out") { h.gain.values.count == 4 }
    XCTAssertEqual(h.gain.values, [-1, -2, -3, -4])
  }

  func testACommandDoesNotHoldUpThoseToOtherObjects() async throws {
    let h = try await makeHarness()
    defer { h.endpointTask.cancel() }
    let mute = try await SwiftOCADevice.OcaMute(role: "Mute", deviceDelegate: h.device)
    XCTAssertEqual(mute.state, .muted)

    try await h.deliver(command(HeldGain.setGain, OcaDB(-1), on: h.gain))
    await assertEventually("the first command did not arrive") { h.gain.isHolding }
    try await h.deliver(command("4.2", OcaMuteState.unmuted, on: mute))
    await assertEventually("the mute waited for the gain") { mute.state == .unmuted }
    XCTAssertEqual(h.gain.values, [])
    h.gain.letGo()
  }

  func testCommandsStayInOrderWhenTheConnectionIsCancelled() async throws {
    let h = try await makeHarness()

    try await h.deliver(command(HeldGain.setGain, OcaDB(-1), on: h.gain))
    await assertEventually("the first command did not arrive") { h.gain.isHolding }
    try await h.deliver(command(HeldGain.setGain, OcaDB(-2), on: h.gain))
    try await h.deliver(command(HeldGain.setGain, OcaDB(-3), on: h.gain))
    try await Task.sleep(for: .milliseconds(50))

    h.endpointTask.cancel()
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(h.gain.values, [])
    h.gain.letGo()
    await assertEventually("not every command was carried out") { h.gain.values.count == 3 }
    XCTAssertEqual(h.gain.values, [-1, -2, -3])
  }

  /// Even from behind a command to an object that one after the `LockWait` is for.
  func testAWaitForALockCanBeAborted() async throws {
    let h = try await makeHarness()
    defer { h.endpointTask.cancel() }
    let lockManager = try await SwiftOCADevice.OcaLockManager(deviceDelegate: h.device)
    let mute = try await SwiftOCADevice.OcaMute(role: "Mute", deviceDelegate: h.device)
    try await h.gain.setLockNoReadWrite(from: LockHolder())

    let wait = SwiftOCA.OcaLockManager.LockWaitParameters(
      target: h.gain.objectNumber,
      type: .lockNoReadWrite,
      timeout: 30
    )
    let methods = SwiftOCA.OcaLockManager.Methods.self
    try await h.deliver(
      command(methods.lockWait.methodID, wait, on: lockManager),
      command("4.2", OcaMuteState.unmuted, on: mute)
    )
    await assertEventually("the wait did not begin") { lockManager.lockWaiterCount == 1 }
    try await h.deliver(
      command("4.2", OcaMuteState.muted, on: mute),
      command(methods.abortWaits.methodID, h.gain.objectNumber, on: lockManager)
    )
    await assertEventually("the wait was not aborted") { lockManager.lockWaiterCount == 0 }
  }
}
