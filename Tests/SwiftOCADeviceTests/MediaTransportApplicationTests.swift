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

@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
@preconcurrency import XCTest

struct CM4TestHarness {
  let device: OcaDevice
  let connection: OcaLocalConnection
  let endpointTask: Task<(), Never>

  static func make() async throws -> CM4TestHarness {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let endpoint = try await OcaLocalDeviceEndpoint(device: device)
    let endpointTask = Task { do { try await endpoint.run() } catch {} }
    let connection = await OcaLocalConnection(endpoint)
    try await connection.connect()
    return CM4TestHarness(device: device, connection: connection, endpointTask: endpointTask)
  }

  func resolve<T: SwiftOCA.OcaRoot>(_ objectNumber: OcaONo) async throws -> T {
    try await connection.resolve(object: OcaObjectIdentification(
      oNo: objectNumber,
      classIdentification: T.classIdentification
    ))
  }
}

@OcaDevice
func XCTAssertThrowsStatus(
  _ status: OcaStatus,
  file: StaticString = #filePath,
  line: UInt = #line,
  _ body: @OcaDevice () async throws -> some Any
) async {
  do {
    _ = try await body()
    XCTFail("expected \(status) to be thrown", file: file, line: line)
  } catch let Ocp1Error.status(thrown) {
    XCTAssertEqual(thrown, status, file: file, line: line)
  } catch {
    XCTFail("unexpected error \(error)", file: file, line: line)
  }
}

@OcaDevice
private final class TestMediaTransportApplication: SwiftOCADevice.OcaMediaTransportApplication {
  var appliedCommands = [(OcaMediaStreamEndpointID, OcaMediaStreamEndpointCommand)]()

  override func addEndpoint(
    endpoint: OcaMediaStreamEndpoint,
    initialStatus: OcaMediaStreamEndpointState,
    from controller: any OcaController
  ) async throws -> OcaMediaStreamEndpoint {
    var endpoint = endpoint
    endpoint.idInternal = (endpoints.map(\.idInternal).max() ?? 0) + 1
    insert(endpoint: endpoint, status: OcaMediaStreamEndpointStatus(state: initialStatus))
    return endpoint
  }

  override func applyEndpointCommand(
    endpointID: OcaMediaStreamEndpointID,
    command: OcaMediaStreamEndpointCommand,
    from controller: any OcaController
  ) async throws {
    _ = try endpoint(endpointID)
    appliedCommands.append((endpointID, command))
  }
}

final class MediaTransportApplicationTests: XCTestCase {
  private static let applicationONo: OcaONo = 0x0001_0010

  @OcaDevice
  private func makeApplication(
    _ harness: CM4TestHarness
  ) async throws -> TestMediaTransportApplication {
    let application = try await TestMediaTransportApplication(
      objectNumber: Self.applicationONo,
      role: "Test Media Transport Application",
      deviceDelegate: harness.device,
      addToRootBlock: true
    )
    application.maxInputEndpoints = 2
    application.maxOutputEndpoints = 1
    application.ports = [
      OcaPort(owner: Self.applicationONo, id: OcaPortID(direction: .output, index: 1), role: "Ch 1"),
    ]
    let inputCounterSet = try OcaCounterSet(
      id: application.makeEndpointCounterSetID(endpointID: 1),
      counter: [OcaCounter(
        id: OcaMediaStreamInputEndpointCounterID.mediaLocked,
        value: 3,
        initialValue: 0,
        role: "MEDIA_LOCKED",
        notifiers: []
      )]
    )
    application.insert(
      endpoint: OcaMediaStreamEndpoint(idInternal: 1, direction: .input, userLabel: "Input 1"),
      status: OcaMediaStreamEndpointStatus(state: .ready),
      counterSet: inputCounterSet
    )
    application.insert(
      endpoint: OcaMediaStreamEndpoint(idInternal: 1001, direction: .output, userLabel: "Output 1"),
      status: OcaMediaStreamEndpointStatus(state: .running)
    )
    return application
  }

  @OcaDevice
  func testEndpointRoundTrips() async throws {
    let harness = try await CM4TestHarness.make()
    defer { harness.endpointTask.cancel() }
    let application = try await makeApplication(harness)
    let client: SwiftOCA.OcaMediaTransportApplication =
      try await harness.resolve(Self.applicationONo)

    let endpoints = try await client.$endpoints._getValue(client, flags: [])
    XCTAssertEqual(endpoints, application.endpoints)
    let output = try await client.getEndpoint(id: 1001)
    XCTAssertEqual(output.direction, .output)
    let outputStatus = try await client.getEndpointStatus(id: 1001)
    XCTAssertEqual(outputStatus.state, .running)
    let counts = try await client.getMaxEndpointCounts()
    XCTAssertEqual(counts, .init(maxOutputCount: 1, maxInputCount: 2))
    let portName = try await client.getPortName(portID: OcaPortID(direction: .output, index: 1))
    XCTAssertEqual(portName, "Ch 1")

    try await client.setEndpointUserLabel(endpointID: 1, label: "Renamed")
    XCTAssertEqual(try application.endpoint(1).userLabel, "Renamed")

    await XCTAssertThrowsStatus(.parameterOutOfRange) { try await client.getEndpoint(id: 7) }
  }

  @OcaDevice
  func testEndpointCommandsAndCounters() async throws {
    let harness = try await CM4TestHarness.make()
    defer { harness.endpointTask.cancel() }
    let application = try await makeApplication(harness)
    let client: SwiftOCA.OcaMediaTransportApplication =
      try await harness.resolve(Self.applicationONo)

    try await client.applyEndpointCommand(endpointID: 1, command: .start)
    XCTAssertEqual(application.appliedCommands.count, 1)
    XCTAssertEqual(application.appliedCommands.first?.0, 1)
    XCTAssertEqual(application.appliedCommands.first?.1, .start)

    // AddEndpoint returns the whole descriptor carrying the allocated ID
    let added = try await client.addEndpoint(
      endpoint: OcaMediaStreamEndpoint(idInternal: 0, direction: .input, userLabel: "Added"),
      initialStatus: .ready
    )
    XCTAssertEqual(added.idInternal, 1002)
    XCTAssertEqual(added.userLabel, "Added")
    XCTAssertEqual(try application.endpoint(1002).direction, .input)
    XCTAssertEqual(try application.endpointStatus(1002).state, .ready)
    await XCTAssertThrowsStatus(.notImplemented) {
      try await client.setEndpointAlignmentLevel(endpointID: 1, level: -18.0)
    }

    let counter = try await client.getEndpointCounter(endpointID: 1, counterID: 1)
    XCTAssertEqual(counter.value, 3)
    // only a counter notifier of the device's may be attached
    await XCTAssertThrowsStatus(.parameterOutOfRange) {
      try await client.attachEndpointCounterNotifier(endpointID: 1, counterID: 1, notifierONo: Self.applicationONo)
    }
    let notifier = try await SwiftOCADevice.OcaCounterNotifier(
      objectNumber: 0x0001_0F00, deviceDelegate: harness.device, addToRootBlock: false
    )
    try await client.attachEndpointCounterNotifier(endpointID: 1, counterID: 1, notifierONo: notifier.objectNumber)
    let attached = try await client.getEndpointCounterSet(endpointID: 1)
    XCTAssertEqual(attached.counter(id: 1)?.notifiers, [notifier.objectNumber])
    try await client.detachEndpointCounterNotifier(endpointID: 1, counterID: 1, notifierONo: notifier.objectNumber)
    let detached = try await client.getEndpointCounterSet(endpointID: 1)
    XCTAssertEqual(detached.counter(id: 1)?.notifiers, [])
    let counterSetID = try detached.id.decode(OcaMediaStreamEndpointCounterSetID.self)
    XCTAssertEqual(counterSetID.ownerONo, Self.applicationONo)
    XCTAssertEqual(counterSetID.endpointID, 1)
  }

  @OcaDevice
  func testEndpointCounterSetsAreKeyedByTheWholeEndpointID() async throws {
    let harness = try await CM4TestHarness.make()
    defer { harness.endpointTask.cancel() }
    let application = try await makeApplication(harness)
    let client: SwiftOCA.OcaMediaTransportApplication =
      try await harness.resolve(Self.applicationONo)

    // two IDs alike in their low 16 bits, which an OcaID16 key would conflate
    for id: OcaMediaStreamEndpointID in [0x0001_0001, 0x0002_0001] {
      application.insert(
        endpoint: OcaMediaStreamEndpoint(idInternal: id, direction: .input, userLabel: "Input \(id)"),
        counterSet: try OcaCounterSet(id: application.makeEndpointCounterSetID(endpointID: id), counter: [])
      )
    }
    let sets = try await client.getEndpointCounterSets()
    XCTAssertEqual(Set(sets.keys), [1, 0x0001_0001, 0x0002_0001])
    let set = try await client.getEndpointCounterSet(endpointID: 0x0002_0001)
    XCTAssertEqual(try set.id.decode(OcaMediaStreamEndpointCounterSetID.self).endpointID, 0x0002_0001)
  }

  @OcaDevice
  func testNetworkInterfaceCounters() async throws {
    let harness = try await CM4TestHarness.make()
    defer { harness.endpointTask.cancel() }
    let interfaceONo: OcaONo = 0x0001_0011
    let interface = try await SwiftOCADevice.OcaNetworkInterface(
      objectNumber: interfaceONo,
      role: "Test Network Interface",
      deviceDelegate: harness.device,
      addToRootBlock: true
    )
    interface.counterSet = OcaCounterSet(counter: [
      OcaCounter(id: 1, value: 1, initialValue: 0, role: "LINK_UP", notifiers: []),
      OcaCounter(id: 2, value: 0, initialValue: 0, role: "LINK_DOWN", notifiers: []),
    ])
    let client: SwiftOCA.OcaNetworkInterface = try await harness.resolve(interfaceONo)

    try interface.increment(counter: OcaNetworkInterfaceCounterID.linkDown)
    let linkDown = try await client.getCounter(counterID: 2)
    XCTAssertEqual(linkDown.value, 1)
    await XCTAssertThrowsStatus(.parameterOutOfRange) {
      try await client.attachCounterNotifier(counterID: 1, oNo: 0x0001_0F01)
    }
    let notifier = try await SwiftOCADevice.OcaCounterNotifier(
      objectNumber: 0x0001_0F01, deviceDelegate: harness.device, addToRootBlock: false
    )
    try await client.attachCounterNotifier(counterID: 1, oNo: notifier.objectNumber)
    XCTAssertEqual(interface.counterSet.counter(id: 1)?.notifiers, [notifier.objectNumber])
    try await client.resetCounters()
    let reset = try await client.getCounter(counterID: 2)
    XCTAssertEqual(reset.value, 0)
    await XCTAssertThrowsStatus(.notImplemented) { try await client.applyCommand(command: .restart) }
  }
}

final class NetworkApplicationDatasetTests: XCTestCase {
  /// A network application's properties are in its block's dataset, but for its state.
  func testApplicationIsSerializedWithItsBlock() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let application = try await TestMediaTransportApplication(
      objectNumber: 0x8000_0001,
      deviceDelegate: device,
      addToRootBlock: true
    )
    let portID = OcaPortID(direction: .output, index: 1)
    let clocks = [portID: OcaPortClockMapEntry(clockONo: 0x8000_0002, srcType: .none)]
    let endpoint = OcaMediaStreamEndpoint(idInternal: 1, direction: .input, userLabel: "Desk", alignmentLevel: -20)
    await Task { @OcaDevice in
      application.portClockMap = clocks
      application.insert(endpoint: endpoint, status: OcaMediaStreamEndpointStatus(state: .running))
    }.value

    let data = try await JSONSerialization.data(withJSONObject: device.rootBlock.serialize())
    let json = try JSONSerialization.jsonObject(with: data) as! [String: any Sendable]
    let members = json["3.2"] as! [[String: any Sendable]]
    let saved = try XCTUnwrap(members.first { $0["_classID"] as? String == "1.7.1" })
    XCTAssertNil(saved["3.11"], "a status is not saved")

    await Task { @OcaDevice in
      application.portClockMap = [:]
      application.endpoints = []
    }.value
    try await device.rootBlock.deserialize(jsonObject: json)
    let restoredClocks = await application.portClockMap
    XCTAssertEqual(restoredClocks, clocks)
    let restoredEndpoints = await application.endpoints
    XCTAssertEqual(restoredEndpoints, [endpoint])
  }
}

final class PropertyChangesTests: XCTestCase {
  /// `propertyChanges` signals every property once for its current value, then the ID of
  /// each property whose value changes.
  func testPropertyChangesSignalsTheChangedPropertyID() async throws {
    let harness = try await CM4TestHarness.make()
    defer { harness.endpointTask.cancel() }
    let application = try await OcaMediaTransportApplication(
      objectNumber: 0x8000_0001,
      deviceDelegate: harness.device
    )
    let propertyCount = await application.allDevicePropertyKeyPaths.count
    var iterator = await application.propertyChanges.makeAsyncIterator()

    var initial = Set<OcaPropertyID>()
    for _ in 0..<propertyCount {
      if let id = try await iterator.next() { initial.insert(id) }
    }
    XCTAssertEqual(initial.count, propertyCount)

    await Task { @OcaDevice in application.adaptationIdentifier = "changed" }.value
    let changed = try await iterator.next()
    XCTAssertEqual(changed, OcaPropertyID("2.4"))
  }
}
