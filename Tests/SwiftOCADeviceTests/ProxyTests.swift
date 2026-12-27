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
private typealias DatagramDeviceEndpoint = OcaIORingDatagramDeviceEndpoint
private typealias DatagramConnection = OcaIORingDatagramConnection
#else
private typealias StreamDeviceEndpoint = OcaFlyingSocksStreamDeviceEndpoint
private typealias StreamConnection = OcaFlyingSocksStreamConnection
private typealias DatagramDeviceEndpoint = OcaFlyingSocksDatagramDeviceEndpoint
private typealias DatagramConnection = OcaFlyingSocksDatagramConnection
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

/// A controller without a transport, which keeps what it is sent.
private actor ProxiedController: OcaController {
  nonisolated let controlProtocol: OcaControlProtocol
  nonisolated var flags: OcaControllerFlags { .supportsLocking }
  private(set) var notifications = [String]()

  init(_ controlProtocol: OcaControlProtocol = .ocp1) { self.controlProtocol = controlProtocol }

  func sendMessages(_ messages: [Ocp1Message], type messageType: OcaMessageType) async throws {
    for message in messages {
      switch message {
      case let message as Ocp1Notification1:
        XCTAssertEqual(messageType, .ocaNtf1)
        let parameters = message.parameters
        notifications.append("""
        EV1 \(message.targetONo) \(message.methodID) \([UInt8](parameters.context)) \
        \(parameters.eventData.event) \([UInt8](parameters.eventData.eventParameters))
        """)
      case let message as Ocp1Notification2:
        XCTAssertEqual(messageType, .ocaNtf2)
        var data = "\([UInt8](message.data))"
        if message.dataFormat == .ocp2, !message.data.isEmpty {
          data = try String(decoding: JSONSerialization.data(
            withJSONObject: JSONSerialization.jsonObject(with: message.data),
            options: .sortedKeys
          ), as: UTF8.self)
        }
        notifications.append("EV2 \(message.event) \(message.notificationType) \(data)")
      default:
        XCTFail("unexpected \(message)")
      }
    }
  }
}

private typealias Methods = SwiftOCA.OcaSubscriptionManager.Methods

private func propertyChanged(_ object: SwiftOCADevice.OcaRoot) -> OcaEvent {
  OcaEvent(emitterONo: object.objectNumber, eventID: OcaPropertyChangedEventID)
}

private func subscription(_ event: OcaEvent) -> OcaSubscription2 {
  OcaSubscription2(
    event: event,
    notificationDeliveryMode: .normal,
    destinationInformation: OcaNetworkAddress()
  )
}

private func subscription(
  _ object: SwiftOCADevice.OcaRoot,
  _ propertyID: OcaPropertyID
) -> OcaPropertyChangeSubscription2 {
  OcaPropertyChangeSubscription2(
    emitter: object.objectNumber,
    property: propertyID,
    notificationDeliveryMode: .normal,
    destinationInformation: OcaNetworkAddress()
  )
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
    try await OcaProxy(host: host, maximumControllers: maximumControllers) {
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

  /// Has a controller of the device's own send a command, and so notify the others.
  func change(
    _ object: SwiftOCADevice.OcaRoot,
    _ methodID: OcaMethodID,
    _ parameters: some Codable & Sendable
  ) async throws {
    let response = try await device.handleCommand(Ocp1Command(
      targetONo: object.objectNumber,
      methodID: methodID,
      parameters: OcaParameters(encoding: parameters, format: .ocp1)
    ), from: ProxiedController())
    XCTAssertEqual(response.statusCode, .ok)
  }

  /// Has a controller send the subscription manager of `target` a command.
  @discardableResult
  func send(
    _ method: OcaAnyMethodDescriptor,
    _ parameters: (any Codable & Sendable)? = nil,
    to target: OcaDevice? = nil,
    from controller: ProxiedController
  ) async throws -> Ocp1Response {
    try await (target ?? host).handleCommand(Ocp1Command(
      targetONo: OcaSubscriptionManagerONo,
      methodID: method.methodID,
      parameters: parameters.map {
        try OcaParameters(
          encoding: $0,
          format: controller.controlProtocol.parameterFormat,
          parameterNames: method.parameterNames
        )
      } ?? OcaParameters()
    ), from: controller)
  }

  @discardableResult
  func subscribe(
    _ controller: ProxiedController,
    to event: OcaEvent,
    of target: OcaDevice? = nil
  ) async throws -> OcaStatus {
    try await send(
      Methods.addSubscription2.erased,
      subscription(event),
      to: target,
      from: controller
    ).statusCode
  }

  /// Has another object take the gain's place and number.
  func replaceGain() async throws -> SwiftOCADevice.OcaMute {
    try await device.deregister(object: gain)
    return try await SwiftOCADevice.OcaMute(
      objectNumber: gain.objectNumber,
      role: "Mute",
      deviceDelegate: device
    )
  }

  func deviceSubscribers(
    to object: SwiftOCADevice.OcaRoot
  ) async -> [SwiftOCADevice.OcaSubscriptionManager.Subscriber] {
    await device.subscriptionManager!.subscribers(to: object.objectNumber)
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

    try await OcaProxy(host: fixture.host) { throw Ocp1Error.notConnected }
    _ = await eventually { await fixture.deviceControllerCount == 0 }
    count = await fixture.deviceControllerCount
    XCTAssertEqual(count, 0)
    // it cannot be left to think that its locks and subscriptions still hold
    let isDisconnected = await eventually { await !connection.isConnected }
    XCTAssertTrue(isDisconnected)
  }

  func testAClientIsNotifiedOfChanges() async throws {
    for controllerProtocol in [OcaControlProtocol.ocp2, .ocp1] {
      let fixture = try await ProxyFixture(controllerProtocol)
      defer { fixture.tearDown() }
      let connection = try await fixture.connect()
      let gain = try await fixture.gain(connection)
      try await gain.subscribe()

      try await fixture.change(fixture.gain, "4.2", OcaDB(-7))
      try await fixture.change(fixture.gain, "2.9", "New")
      let isChanged = await eventually { @OcaConnectionActor in
        guard case let .success(value) = gain.gain, case let .success(label) = gain.label else {
          return false
        }
        return value.value == -7 && label == "New"
      }
      XCTAssertTrue(isChanged)
      try await connection.disconnect()
    }
  }

  /// A controller of the device and one of the proxy send the same commands: they are to have
  /// the same answers, and the same notifications.
  func testSubscriptionsAreAsTheDevicesOwn() async throws {
    for controllerProtocol in [OcaControlProtocol.ocp2, .ocp1] {
      let fixture = try await ProxyFixture(controllerProtocol)
      defer { fixture.tearDown() }
      let mute = try await SwiftOCADevice.OcaMute(role: "Mute", deviceDelegate: fixture.device)
      let direct = ProxiedController(controllerProtocol)
      let proxied = ProxiedController(controllerProtocol)

      func both(
        _ method: OcaAnyMethodDescriptor,
        _ parameters: any Codable & Sendable
      ) async throws {
        let expected = try await fixture.send(method, parameters, to: fixture.device, from: direct)
        let response = try await fixture.send(method, parameters, from: proxied)
        XCTAssertEqual(response.statusCode, expected.statusCode, method.name)
        XCTAssertEqual(
          comparable(response.parameters),
          comparable(expected.parameters),
          method.name
        )
      }
      func change(line: UInt = #line) async throws {
        let count = await direct.notifications.count
        try await fixture.change(fixture.gain, "4.2", OcaDB(-Float(count + 1)))
        try await fixture.change(fixture.gain, "2.9", "Label \(count)")
        try await fixture.change(mute, "4.2", OcaMuteState.muted)
        try await fixture.change(mute, "4.2", OcaMuteState.unmuted)
        let expected = await direct.notifications
        _ = await eventually { await proxied.notifications.count >= expected.count }
        let notifications = await proxied.notifications
        // there is no order between those of one event
        XCTAssertEqual(
          notifications[min(count, notifications.count)...].sorted(),
          expected[count...].sorted(),
          line: line
        )
      }

      let gainEvent = propertyChanged(fixture.gain), muteEvent = propertyChanged(mute)
      let missing = OcaEvent(emitterONo: 0x00DE_AD00, eventID: OcaPropertyChangedEventID)
      let subscriber = OcaMethod(oNo: 77, methodID: OcaMethodID("5.6"))
      let ev1 = OcaSubscription(
        event: gainEvent,
        subscriber: subscriber,
        subscriberContext: OcaBlob([1, 2, 3]),
        notificationDeliveryMode: .normal,
        destinationInformation: OcaNetworkAddress()
      )
      let ev1Property = OcaPropertyChangeSubscription(
        emitter: gainEvent.emitterONo,
        property: OcaPropertyID("4.1"),
        subscriber: subscriber,
        subscriberContext: OcaBlob([4]),
        notificationDeliveryMode: .normal,
        destinationInformation: OcaNetworkAddress()
      )
      let property = subscription(fixture.gain, OcaPropertyID("4.1"))
      let list = OcaSubscription2List(
        events: [missing, gainEvent, muteEvent],
        notificationDeliveryMode: .normal,
        destinationInformation: OcaNetworkAddress()
      )
      let propertyList = OcaPropertyChangeSubscription2List(
        emitters: [muteEvent.emitterONo, missing.emitterONo, gainEvent.emitterONo],
        properties: [OcaPropertyID("4.1"), OcaPropertyID("4.1"), OcaPropertyID("2.3")],
        notificationDeliveryMode: .normal,
        destinationInformation: OcaNetworkAddress()
      )

      // on OCP.2 those of EV1 are refused
      try await both(Methods.addSubscription.erased, ev1)
      try await both(Methods.addPropertyChangeSubscription.erased, ev1Property)
      try await change()
      try await both(Methods.addPropertyChangeSubscription2.erased, property)
      try await both(Methods.addPropertyChangeSubscription2.erased, property)
      try await both(Methods.addSubscription2.erased, subscription(missing))
      try await both(Methods.addSubscription2List.erased, list)
      try await both(Methods.addPropertyChangeSubscription2List.erased, propertyList)
      try await change()
      try await both(Methods.removeSubscription2.erased, subscription(gainEvent))
      try await both(Methods.removeSubscription.erased, SwiftOCA.OcaSubscriptionManager
        .RemoveSubscriptionParameters(event: gainEvent, subscriber: subscriber))
      try await change()
      try await both(Methods.removePropertyChangeSubscription.erased, SwiftOCA
        .OcaSubscriptionManager.RemovePropertyChangeSubscriptionParameters(
          emitter: gainEvent.emitterONo, property: OcaPropertyID("4.1"), subscriber: subscriber
        ))
      try await both(Methods.removePropertyChangeSubscription2.erased, property)
      try await both(Methods.removeSubscription2List.erased, list)
      try await change()
      try await both(Methods.removePropertyChangeSubscription2List.erased, propertyList)
      try await change()

      let count = await direct.notifications.count
      XCTAssertGreaterThan(count, 10)
      try await Task.sleep(for: .milliseconds(50))
      let proxiedCount = await proxied.notifications.count
      XCTAssertEqual(proxiedCount, count)
      // nor does the device still send what no one is subscribed to
      for object in [fixture.gain, mute] {
        let subscribers = await fixture.deviceSubscribers(to: object)
        XCTAssertTrue(subscribers.isEmpty)
      }
    }
  }

  /// The order is the device's, between objects too.
  func testNotificationsKeepTheirOrder() async throws {
    for controllerProtocol in [OcaControlProtocol.ocp2, .ocp1] {
      let fixture = try await ProxyFixture(controllerProtocol)
      defer { fixture.tearDown() }
      let mute = try await SwiftOCADevice.OcaMute(role: "Mute", deviceDelegate: fixture.device)
      let controller = ProxiedController(controllerProtocol)
      let direct = ProxiedController(controllerProtocol)
      for object in [fixture.gain, mute] {
        try await fixture.subscribe(controller, to: propertyChanged(object))
        try await fixture.subscribe(direct, to: propertyChanged(object), of: fixture.device)
      }

      for index in 0..<100 {
        try await fixture.change(fixture.gain, "4.2", OcaDB(-Float(index % 90) - 1))
        let state = index.isMultiple(of: 2) ? OcaMuteState.unmuted : .muted
        try await fixture.change(mute, "4.2", state)
      }
      _ = await eventually { await controller.notifications.count >= 200 }
      let (notifications, expected) = await (controller.notifications, direct.notifications)
      XCTAssertEqual(expected.count, 200)
      XCTAssertEqual(notifications, expected)
    }
  }

  /// The device may notify of a change before its answer to the subscription.
  func testNoChangeIsMissedWhileSubscribing() async throws {
    let fixture = try await ProxyFixture()
    defer { fixture.tearDown() }
    for index in 0..<20 {
      let controller = ProxiedController(.ocp2)
      async let status = fixture.subscribe(controller, to: propertyChanged(fixture.gain))
      while await fixture.deviceSubscribers(to: fixture.gain).isEmpty { await Task.yield() }
      try await fixture.change(fixture.gain, "2.9", "Label \(index)")
      _ = try await status
      let isNotified = await eventually { await !controller.notifications.isEmpty }
      XCTAssertTrue(isNotified)
      await fixture.host.expire(controller: controller)
      _ = await eventually { await fixture.deviceSubscribers(to: fixture.gain).isEmpty }
    }
  }

  /// The device has one subscription for all of a controller's to an event.
  func testSubscriptionsCanBeAddedAndRemovedAtOnce() async throws {
    let fixture = try await ProxyFixture()
    defer { fixture.tearDown() }
    let controller = ProxiedController(.ocp2)
    func property(_ index: Int) -> OcaPropertyChangeSubscription2 {
      subscription(fixture.gain, OcaPropertyID(index.isMultiple(of: 2) ? "4.1" : "2.3"))
    }
    let add = Methods.addPropertyChangeSubscription2.erased
    let remove = Methods.removePropertyChangeSubscription2.erased
    try await fixture.send(add, property(0), from: controller)
    for index in 0..<1000 {
      async let removed = fixture.send(remove, property(index), from: controller)
      async let added = fixture.send(add, property(index + 1), from: controller)
      let statuses = try await [removed.statusCode, added.statusCode]
      XCTAssertEqual(statuses, [.ok, .ok])
      let subscribers = await fixture.deviceSubscribers(to: fixture.gain)
      XCTAssertEqual(subscribers.count, 1, "after \(index)")
    }
  }

  /// OCP.1 devices from before EV2 are most of those that need a proxy.
  func testAnOcp1DeviceIsSubscribedToByEv1() async throws {
    let fixture = try await ProxyFixture(.ocp2)
    defer { fixture.tearDown() }
    try await fixture.subscribe(ProxiedController(.ocp2), to: propertyChanged(fixture.gain))
    let subscribers = await fixture.deviceSubscribers(to: fixture.gain)
    XCTAssertEqual(subscribers.flatMap { $0.subscriptions.map(\.version) }, [.ev1])
  }

  /// The device drops the subscriptions to an object that it removes. A controller can make them
  /// again to the one that is given its number, and is notified by each.
  func testAnObjectsNumberCanBeUsedAgain() async throws {
    for controllerProtocol in [OcaControlProtocol.ocp2, .ocp1] {
      let fixture = try await ProxyFixture(controllerProtocol)
      defer { fixture.tearDown() }
      let (controller, direct) = (
        ProxiedController(controllerProtocol),
        ProxiedController(controllerProtocol)
      )
      let add = Methods.addPropertyChangeSubscription2.erased
      let properties = [OcaPropertyID("4.1"), OcaPropertyID("2.3")]
        .map { subscription(fixture.gain, $0) }
      for property in properties {
        let response = try await fixture.send(add, property, from: controller)
        XCTAssertEqual(response.statusCode, .ok)
      }
      try await fixture.change(fixture.gain, "4.2", OcaDB(-1))
      _ = await eventually { await controller.notifications.count == 1 }

      let mute = try await fixture.replaceGain()
      // the first makes the device notify of them all
      let response = try await fixture.send(add, properties[0], from: controller)
      XCTAssertEqual(response.statusCode, .ok)
      let again = try await fixture.send(add, properties[0], from: controller)
      XCTAssertEqual(again.statusCode, .invalidRequest)
      try await fixture.send(add, properties[1], from: controller)
      for property in properties {
        try await fixture.send(add, property, to: fixture.device, from: direct)
      }
      try await fixture.change(mute, "4.2", OcaMuteState.unmuted)
      try await fixture.change(mute, "2.9", "Label")
      let expected = await direct.notifications
      _ = await eventually { await controller.notifications.count == 1 + expected.count }
      let notifications = await controller.notifications
      XCTAssertEqual(Array(notifications.dropFirst()), expected)
    }
  }

  /// A controller that is told of the device's objects can use a new one at once, and one that
  /// is not told, once a command has failed.
  func testCommandsReachANewObjectWithAnOldNumber() async throws {
    for controllerProtocol in [OcaControlProtocol.ocp2, .ocp1] {
      for isTold in [true, false] {
        let fixture = try await ProxyFixture(controllerProtocol)
        defer { fixture.tearDown() }
        let controller = ProxiedController(controllerProtocol)
        func set(_ value: some Codable & Sendable, _ name: String) async throws -> OcaStatus {
          try await fixture.host.handleCommand(Ocp1Command(
            targetONo: fixture.gain.objectNumber,
            methodID: "4.2",
            parameters: OcaParameters(
              encoding: value,
              format: controllerProtocol.parameterFormat,
              parameterNames: [name]
            )
          ), from: controller).statusCode
        }
        var status = try await set(OcaDB(-1), "Gain")
        XCTAssertEqual(status, .ok)
        if isTold {
          let rootBlock = await fixture.device.rootBlock!
          try await fixture.subscribe(controller, to: propertyChanged(rootBlock))
        }

        let mute = try await fixture.replaceGain()
        if isTold {
          let isNotified = await eventually { await controller.notifications.count == 2 }
          XCTAssertTrue(isNotified)
        } else {
          status = try await set(OcaMuteState.unmuted, "State")
          XCTAssertNotEqual(status, .ok)
        }
        status = try await set(OcaMuteState.unmuted, "State")
        XCTAssertEqual(status, .ok)
        let state = await mute.state
        XCTAssertEqual(state, .unmuted)
      }
    }
  }

  func testAnExceptionIsPassedOn() async throws {
    let fixture = try await ProxyFixture(.ocp1)
    defer { fixture.tearDown() }
    let controller = ProxiedController(.ocp1)
    let event = propertyChanged(fixture.gain)
    try await fixture.subscribe(controller, to: event)
    let exception = try Ocp1Notification2(
      event: event,
      notificationType: .exception,
      data: Ocp1Encoder().encode(Ocp1Notification2ExceptionData(
        exceptionType: .objectDeleted,
        tryAgain: false,
        exceptionData: OcaBlob()
      ))
    )
    for deviceController in await fixture.deviceEndpoint.controllers {
      try await deviceController.sendMessages([exception], type: .ocaNtf2)
    }
    let isNotified = await eventually { await !controller.notifications.isEmpty }
    XCTAssertTrue(isNotified)
    let notifications = await controller.notifications
    XCTAssertEqual(notifications, ["EV2 \(event) exception \([UInt8](exception.data))"])
  }

  /// The host's objects have the numbers of the device's, but are not what a controller means.
  func testTheHostsOwnChangesAreItsOwn() async throws {
    let fixture = try await ProxyFixture()
    defer { fixture.tearDown() }
    let (controller, inProcess) = (ProxiedController(.ocp2), ProxiedController(.ocp2))
    let (host, device) = await (fixture.host.deviceManager!, fixture.device.deviceManager!)
    try await fixture.subscribe(controller, to: propertyChanged(host))
    try await fixture.host.subscriptionManager!
      .addSubscription(.subscription2(subscription(propertyChanged(host))), for: inProcess)

    for (manager, name) in [(host, "Host"), (device, "Device")] {
      await { @OcaDevice in manager.deviceName = name }()
    }
    for (controller, name) in [(controller, "Device"), (inProcess, "Host")] {
      let isNotified = await eventually { await !controller.notifications.isEmpty }
      XCTAssertTrue(isNotified)
      let notifications = await controller.notifications
      XCTAssertEqual(notifications.count, 1)
      XCTAssertTrue(notifications.first?.contains("\"\(name)\"") == true)
    }
  }

  /// A device would take the proxy's connection to be the controller's.
  func testTheSecurityManagersEventsNeedTransportSecurity() async throws {
    let fixture = try await ProxyFixture()
    defer { fixture.tearDown() }
    let status = try await fixture.subscribe(
      ProxiedController(.ocp2),
      to: OcaEvent(emitterONo: OcaSecurityManagerONo, eventID: OcaPropertyChangedEventID)
    )
    XCTAssertEqual(status, .notImplemented)
  }

  /// Each is asked for over the network, but not one after another.
  func testAListCanBeLong() async throws {
    let fixture = try await ProxyFixture()
    defer { fixture.tearDown() }
    var events = [OcaEvent]()
    for index in 0..<500 {
      try await events.append(propertyChanged(
        SwiftOCADevice.OcaMute(role: "Mute \(index)", deviceDelegate: fixture.device)
      ))
    }
    events.insert(OcaEvent(emitterONo: 0x00DE_AD00, eventID: OcaPropertyChangedEventID), at: 250)
    let controller = ProxiedController(.ocp2)
    let list = OcaSubscription2List(
      events: events,
      notificationDeliveryMode: .normal,
      destinationInformation: OcaNetworkAddress()
    )
    let response = try await fixture.send(
      Methods.addSubscription2List.erased,
      list,
      from: controller
    )
    let statuses = try response.parameters.decode(
      [OcaStatus].self,
      parameterNames: Methods.addSubscription2List.erased.resultNames
    )
    XCTAssertEqual(statuses.count, events.count)
    XCTAssertEqual(statuses.indices.filter { statuses[$0] != .ok }, [250])
    XCTAssertEqual(statuses[250], .badONo)

    try await fixture.send(Methods.removeSubscription2List.erased, list, from: controller)
    let manager = await fixture.device.subscriptionManager!
    for event in events {
      let subscribers = await manager.subscribers(to: event.emitterONo)
      XCTAssertTrue(subscribers.isEmpty)
    }
  }

  /// It cannot see that the proxy's connection has ended, and would go on sending to it.
  func testADatagramDeviceIsUnsubscribedFrom() async throws {
    let (device, host) = (OcaDevice(), OcaDevice())
    try await device.initializeDefaultObjects()
    try await host.initializeDefaultObjects()
    let gain = try await SwiftOCADevice.OcaGain(role: "Main", deviceDelegate: device)
    let socket = try Socket(domain: AF_INET, type: .datagram)
    try socket.bind(to: .inet(ip4: "127.0.0.1", port: 0))
    let port = try boundPort(of: socket)
    try socket.close()
    let endpoint = try await DatagramDeviceEndpoint(
      address: localhostAddress(port: port),
      timeout: .seconds(5),
      device: device
    )
    let task = Task { try await endpoint.run() }
    defer { task.cancel() }
    try await Task.sleep(for: .milliseconds(100))
    try await OcaProxy(host: host) {
      try DatagramConnection(deviceAddress: localhostAddress(port: port))
    }

    let controller = ProxiedController(.ocp2)
    let response = try await host.handleCommand(Ocp1Command(
      targetONo: OcaSubscriptionManagerONo,
      methodID: Methods.addSubscription2.methodID,
      parameters: OcaParameters(encoding: subscription(propertyChanged(gain)), format: .ocp2)
    ), from: controller)
    XCTAssertEqual(response.statusCode, .ok)
    let manager = await device.subscriptionManager!
    var subscribers = await manager.subscribers(to: gain.objectNumber)
    XCTAssertEqual(subscribers.count, 1)
    await host.expire(controller: controller)
    // well before the device would give up a controller that it no longer hears from
    subscribers = await manager.subscribers(to: gain.objectNumber)
    XCTAssertEqual(subscribers.count, 0)
  }

  /// It is for the whole device, which says what has changed when they are enabled again.
  func testNotificationsCanBeDisabled() async throws {
    for controllerProtocol in [OcaControlProtocol.ocp2, .ocp1] {
      let fixture = try await ProxyFixture(controllerProtocol)
      defer { fixture.tearDown() }
      let controller = ProxiedController(controllerProtocol)
      let synchronize = OcaEvent(
        emitterONo: OcaSubscriptionManagerONo,
        eventID: SwiftOCA.OcaSubscriptionManager.SynchronizeStateEventID
      )
      for event in [propertyChanged(fixture.gain), synchronize] {
        try await fixture.subscribe(controller, to: event)
      }
      try await fixture.send(Methods.disableNotifications.erased, from: controller)
      let state = await fixture.device.subscriptionManager!.state
      XCTAssertEqual(state, .eventsDisabled)
      try await fixture.change(fixture.gain, "4.2", OcaDB(-1))
      try await fixture.send(Methods.reEnableNotifications.erased, from: controller)
      let isNotified = await eventually { await !controller.notifications.isEmpty }
      XCTAssertTrue(isNotified)
      let notifications = await controller.notifications
      XCTAssertEqual(notifications.count, 1)
      XCTAssertTrue(notifications.first?.hasPrefix("EV2 \(synchronize) ") == true)
    }
  }
}
#endif
