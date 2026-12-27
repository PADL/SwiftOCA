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
import FlyingSocks
import Foundation
@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
import SwiftOCAProxy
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

private func boundPort(of socket: Socket) throws -> UInt16 {
  guard case let .ip4(_, port) = try socket.sockname() else {
    throw SocketError.unsupportedAddress
  }
  return port
}

// the platform's native backend: io_uring on Linux, FlyingSocks elsewhere
#if canImport(IORing)
private typealias StreamDeviceEndpoint = OcaIORingStreamDeviceEndpoint
private typealias StreamConnection = OcaIORingStreamConnection
#else
private typealias StreamDeviceEndpoint = OcaFlyingSocksStreamDeviceEndpoint
private typealias StreamConnection = OcaFlyingSocksStreamConnection
#endif

private func startStreamEndpoint(
  device: OcaDevice,
  controlProtocol: OcaControlProtocol
) async throws -> (StreamDeviceEndpoint, Task<(), any Error>, UInt16) {
  #if canImport(IORing)
  // it binds only once it runs, so reserve a port for it
  let socket = try Socket(domain: AF_INET, type: .stream)
  try socket.bind(to: .inet(ip4: "127.0.0.1", port: 0))
  let port = try boundPort(of: socket)
  try socket.close()
  #else
  let port: UInt16 = 0
  #endif
  let endpoint = try await StreamDeviceEndpoint(
    address: localhostAddress(port: port),
    timeout: .seconds(5),
    device: device,
    controlProtocol: controlProtocol
  )
  #if canImport(IORing)
  return (endpoint, Task { try await endpoint.run() }, port)
  #else
  let socket = try await endpoint.bind()
  return try (endpoint, Task { try await endpoint.serve(on: socket) }, boundPort(of: socket))
  #endif
}

private actor ProxiedController: OcaController {
  nonisolated var flags: OcaControllerFlags { .supportsLocking }
  func sendMessages(_ messages: [Ocp1Message], type messageType: OcaMessageType) async throws {}
}

/// A device behind a proxy, whose controllers speak the other protocol.
private struct ProxyFixture {
  let device = OcaDevice()
  let host = OcaDevice()
  let gain: SwiftOCADevice.OcaGain
  let deviceEndpoint: StreamDeviceEndpoint
  let proxyPort: UInt16
  let controllerProtocol: OcaControlProtocol
  let responseTimeout: Duration
  let tasks: [Task<(), any Error>]

  init(
    _ controllerProtocol: OcaControlProtocol = .ocp2,
    maximumControllers: Int = 32,
    responseTimeout: Duration = .seconds(5),
    hasDevice: Bool = true
  ) async throws {
    self.controllerProtocol = controllerProtocol
    self.responseTimeout = responseTimeout
    let deviceProtocol: OcaControlProtocol = controllerProtocol == .ocp2 ? .ocp1 : .ocp2
    try await device.initializeDefaultObjects()
    _ = try await SwiftOCADevice.OcaLockManager(deviceDelegate: device)
    gain = try await SwiftOCADevice.OcaGain(role: "Main", deviceDelegate: device)
    let (deviceEndpoint, deviceTask, devicePort) = try await startStreamEndpoint(
      device: device,
      controlProtocol: deviceProtocol
    )
    self.deviceEndpoint = deviceEndpoint

    try await host.initializeDefaultObjects()
    await OcaProxy(host: host, maximumControllers: maximumControllers) {
      try StreamConnection(
        deviceAddress: localhostAddress(port: hasDevice ? devicePort : 1),
        options: OcaConnectionOptions(
          responseTimeout: responseTimeout,
          controlProtocol: deviceProtocol
        )
      )
    }
    let (_, proxyTask, proxyPort) = try await startStreamEndpoint(
      device: host,
      controlProtocol: controllerProtocol
    )
    self.proxyPort = proxyPort
    tasks = [deviceTask, proxyTask]
    try await Task.sleep(for: .milliseconds(100))
  }

  @OcaConnectionActor
  func connect() async throws -> OcaConnection {
    let connection = try StreamConnection(
      deviceAddress: localhostAddress(port: proxyPort),
      options: OcaConnectionOptions(
        flags: [],
        responseTimeout: responseTimeout,
        controlProtocol: controllerProtocol
      )
    )
    try await connection.connect()
    return connection
  }

  func gain(_ connection: OcaConnection) async throws -> SwiftOCA.OcaGain {
    try await connection.resolve(objectOfUnknownClass: gain.objectNumber)
  }

  var deviceControllerCount: Int {
    get async { await deviceEndpoint.controllers.count }
  }

  func tearDown() {
    tasks.forEach { $0.cancel() }
  }
}

private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
  let deadline = ContinuousClock.now + .seconds(5)
  while ContinuousClock.now < deadline {
    if try await condition() { return true }
    try? await Task.sleep(for: .milliseconds(20))
  }
  return try await condition()
}

private func assertStatus<T>(
  _ status: OcaStatus,
  line: UInt = #line,
  _ body: () async throws -> T
) async {
  do {
    _ = try await body()
    XCTFail("succeeded, instead of \(status)", line: line)
  } catch {
    XCTAssertEqual(error as? Ocp1Error, .status(status), line: line)
  }
}

/// The parameters as what can be compared: a map's items have no order.
private func comparable(_ parameters: OcaParameters) -> NSObject {
  parameters.ocp2Parameters.map { NSDictionary(dictionary: $0) }
    ?? NSArray(array: parameters.parameterData.sorted())
}

final class ProxyTests: XCTestCase {
  func testAControllerReachesTheDevice() async throws {
    for controllerProtocol in [OcaControlProtocol.ocp2, .ocp1] {
      let fixture = try await ProxyFixture(controllerProtocol)
      defer { fixture.tearDown() }
      let connection = try await fixture.connect()

      // the tree is the device's own, not that of the device that the endpoint belongs to
      let members = try await connection.rootBlock.resolveActionObjectsRecursive()
      XCTAssertTrue(members.contains { $0.memberObject.objectNumber == fixture.gain.objectNumber })

      let gain = try await fixture.gain(connection)
      await { @OcaDevice in
        fixture.gain.gain = OcaBoundedPropertyValue(value: -6, in: -100...12)
      }()
      let value = try await gain.$gain._getValue(gain, flags: [])
      XCTAssertEqual(value, OcaBoundedPropertyValue(value: -6, in: -100...12))
      try await gain.$gain._setValue(gain, OcaBoundedPropertyValue<OcaDB>(value: -3, in: -100...12))
      let deviceValue = await fixture.gain.gain.value
      XCTAssertEqual(deviceValue, -3)

      let found = try await connection.rootBlock.findActionObjectsByRole(
        searchName: "Main",
        nameComparisonType: .exact,
        resultFlags: [.oNo, .role]
      )
      XCTAssertEqual(found.map(\.oNo), [fixture.gain.objectNumber])
      XCTAssertEqual(found.map(\.role), ["Main"])
      try await connection.disconnect()
    }
  }

  /// Every method that only reads is answered as the device itself answers it.
  func testAnswersAreTheDevicesOwn() async throws {
    for controllerProtocol in [OcaControlProtocol.ocp2, .ocp1] {
      let fixture = try await ProxyFixture(controllerProtocol)
      defer { fixture.tearDown() }
      let (_, directTask, port) = try await startStreamEndpoint(
        device: fixture.device,
        controlProtocol: controllerProtocol
      )
      defer { directTask.cancel() }
      try await Task.sleep(for: .milliseconds(100))
      let direct = try await StreamConnection(
        deviceAddress: localhostAddress(port: port),
        options: OcaConnectionOptions(flags: [], controlProtocol: controllerProtocol)
      )
      try await direct.connect()
      let proxied = try await fixture.connect()

      let getters = await { @OcaDevice in
        var getters = [(OcaONo, OcaMethodID)]()
        for (objectNumber, object) in await fixture.device.objects {
          var methodIDs = Set(object.devicePropertyDescriptors.compactMap(\.getMethodID))
          for method in type(of: object).deviceMethods
            where method.method.parametersType == nil && method.method.resultType != nil
          {
            methodIDs.insert(method.methodID)
          }
          getters += methodIDs.map { (objectNumber, $0) }
        }
        return getters
      }()
      XCTAssertGreaterThan(getters.count, 50)
      // a block's data is a file with a date in it
      for (objectNumber, methodID) in getters where methodID != OcaMethodID("3.25") {
        let command = Ocp1Command(
          targetONo: objectNumber,
          methodID: methodID,
          parameters: OcaParameters()
        )
        let expected = try await direct.sendCommandRrq(command)
        let response = try await proxied.sendCommandRrq(command)
        let name = "\(objectNumber) \(methodID)"
        // what has no value is null on OCP.2, and not implemented on OCP.1
        if expected.statusCode == .ok, response.statusCode == .notImplemented,
           expected.parameters.ocp2Parameters?.values.allSatisfy({ $0 is NSNull }) == true
        {
          continue
        }
        XCTAssertEqual(response.statusCode, expected.statusCode, name)
        XCTAssertEqual(comparable(response.parameters), comparable(expected.parameters), name)
      }
      try await direct.disconnect()
      try await proxied.disconnect()
    }
  }

  func testWhatIsNotKnownIsRefused() async throws {
    for controllerProtocol in [OcaControlProtocol.ocp2, .ocp1] {
      let fixture = try await ProxyFixture(controllerProtocol)
      defer { fixture.tearDown() }
      let connection = try await fixture.connect()
      let gain = try await fixture.gain(connection)

      let missing = SwiftOCA.OcaGain(objectNumber: 0x00DE_AD00)
      await connection.add(object: missing)
      await assertStatus(.badONo) { try await missing.$gain._getValue(missing, flags: []) }
      let unknown = Ocp1Command(
        targetONo: gain.objectNumber,
        methodID: "4.99",
        parameters: OcaParameters()
      )
      let response = try await connection.sendCommandRrq(unknown)
      XCTAssertEqual(response.statusCode, .notImplemented)
      let wrong = Ocp1Command(
        targetONo: gain.objectNumber,
        methodID: "4.2",
        parameters: OcaParameters()
      )
      let refusal = try await connection.sendCommandRrq(wrong)
      XCTAssertEqual(
        refusal.statusCode,
        controllerProtocol == .ocp2 ? .parameterError : .parameterOutOfRange
      )
      try await connection.disconnect()
    }
  }

  /// Each controller has the locks it takes, and leaves none behind.
  func testControllersHaveLocksOfTheirOwn() async throws {
    for controllerProtocol in [OcaControlProtocol.ocp2, .ocp1] {
      let fixture = try await ProxyFixture(controllerProtocol)
      defer { fixture.tearDown() }
      let (first, second) = try await (fixture.connect(), fixture.connect())
      let (firstGain, secondGain) = try await (fixture.gain(first), fixture.gain(second))

      try await firstGain.setLockNoReadWrite()
      _ = try await firstGain.$gain._getValue(firstGain, flags: [])
      await assertStatus(.locked) { try await secondGain.$gain._getValue(secondGain, flags: []) }

      try await first.disconnect()
      let isUnlocked = await eventually {
        await (try? secondGain.$gain._getValue(secondGain, flags: [])) != nil
      }
      XCTAssertTrue(isUnlocked)
      let count = await fixture.deviceControllerCount
      XCTAssertEqual(count, 1, "the first controller's connection to the device is still open")
      try await second.disconnect()
    }
  }

  /// It may take longer than either the controller or the proxy waits for other commands.
  func testAControllerCanWaitForALock() async throws {
    for controllerProtocol in [OcaControlProtocol.ocp2, .ocp1] {
      let fixture = try await ProxyFixture(controllerProtocol, responseTimeout: .milliseconds(300))
      defer { fixture.tearDown() }
      let (first, second) = try await (fixture.connect(), fixture.connect())
      let firstGain = try await fixture.gain(first)
      try await firstGain.setLockNoReadWrite()

      let lockManager = SwiftOCA.OcaLockManager()
      await second.add(object: lockManager)
      async let wait: () = lockManager.lockWait(
        target: firstGain.objectNumber,
        type: .lockNoReadWrite,
        timeout: 3
      )
      try await Task.sleep(for: .milliseconds(900))
      try await firstGain.unlock()
      try await wait
      await assertStatus(.locked) { try await firstGain.$gain._getValue(firstGain, flags: []) }
      try await first.disconnect()
      try await second.disconnect()
    }
  }

  /// A controller cannot be left to think that its locks still hold.
  func testLosingTheDeviceEndsTheControllersSession() async throws {
    let fixture = try await ProxyFixture()
    defer { fixture.tearDown() }
    let connection = try await fixture.connect()
    _ = try await fixture.gain(connection)

    for controller in await fixture.deviceEndpoint.controllers {
      try await (controller as? any OcaControllerInternal)?.close()
    }
    let isDisconnected = await eventually { await !connection.isConnected }
    XCTAssertTrue(isDisconnected)

    // it can start again
    let next = try await fixture.connect()
    _ = try await fixture.gain(next)
    try await next.disconnect()
  }

  func testAControllerIsDisconnectedIfThereIsNoDevice() async throws {
    let fixture = try await ProxyFixture(hasDevice: false)
    defer { fixture.tearDown() }
    let connection = try await fixture.connect()
    let role = try? await connection.rootBlock.$role._getValue(connection.rootBlock, flags: [])
    XCTAssertNil(role)
    let isDisconnected = await eventually { await !connection.isConnected }
    XCTAssertTrue(isDisconnected)
  }

  func testTheNumberOfControllersIsLimited() async throws {
    let fixture = try await ProxyFixture(maximumControllers: 1)
    defer { fixture.tearDown() }
    let first = try await fixture.connect()
    _ = try await fixture.gain(first)
    let second = try await fixture.connect()
    let refused = try? await fixture.gain(second)
    XCTAssertNil(refused)
    let count = await fixture.deviceControllerCount
    XCTAssertEqual(count, 1)

    // its place is free once it has gone
    try await first.disconnect()
    let isServed = await eventually {
      guard let third = try? await fixture.connect() else { return false }
      let gain = try? await fixture.gain(third)
      try? await third.disconnect()
      return gain != nil
    }
    XCTAssertTrue(isServed)
  }

  /// The reset would be of the device that the proxy is served by, which has nothing to do
  /// with the one that the controller means.
  func testAResetIsRefused() async throws {
    let fixture = try await ProxyFixture(.ocp2)
    defer { fixture.tearDown() }
    let connection = try await fixture.connect()
    try await connection.sendMessagePduData(OcaControlProtocol.ocp2.encodePdu(
      [Ocp2DeviceReset(resetKey: Data(repeating: 1, count: 16))],
      type: .ocaCmd
    ))
    _ = try await fixture.gain(connection)
    try await connection.disconnect()
  }

  /// It could otherwise take a lock that nothing releases.
  func testALateCommandOfAnExpiredControllerIsRefused() async throws {
    let fixture = try await ProxyFixture()
    defer { fixture.tearDown() }
    let controller = ProxiedController()
    let command = Ocp1Command(
      targetONo: fixture.gain.objectNumber,
      methodID: "1.3",
      parameters: OcaParameters()
    )
    let response = await fixture.host.handleCommand(command, from: controller)
    XCTAssertEqual(response.statusCode, .ok)

    await fixture.host.expire(controller: controller)
    let late = await fixture.host.handleCommand(command, from: controller)
    XCTAssertEqual(late.statusCode, .deviceError)
    let isDisconnected = await eventually { await fixture.deviceControllerCount == 0 }
    XCTAssertTrue(isDisconnected)
  }

  func testAReplacedProxyLeavesTheDevice() async throws {
    let fixture = try await ProxyFixture()
    defer { fixture.tearDown() }
    let connection = try await fixture.connect()
    _ = try await fixture.gain(connection)
    var count = await fixture.deviceControllerCount
    XCTAssertEqual(count, 1)

    await OcaProxy(host: fixture.host) { throw Ocp1Error.notConnected }
    _ = await eventually { await fixture.deviceControllerCount == 0 }
    count = await fixture.deviceControllerCount
    XCTAssertEqual(count, 0)
    try await connection.disconnect()
  }
}
#endif
