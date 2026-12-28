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

private actor RecordingController: OcaController {
  nonisolated var flags: OcaControllerFlags { .supportsLocking }
  private(set) var eventData = [Data]()
  private var delay = Duration.zero

  func set(delay: Duration) { self.delay = delay }

  func values<T: Codable & Sendable>(_ type: T.Type, of propertyID: OcaPropertyID) throws -> [T] {
    try eventData.compactMap {
      let data = try OcaAnyPropertyChangedEventData(data: $0)
      guard data.propertyID == propertyID else { return nil }
      return try OcaPropertyChangedEventData<T>(eventData: data).propertyValue
    }
  }

  func sendMessages(_ messages: [Ocp1Message], type messageType: OcaMessageType) async throws {
    try Task.checkCancellation()
    if delay > .zero { try await Task.sleep(for: delay) }
    for case let notification as Ocp1Notification2 in messages {
      try eventData.append(notification.eventData.data)
    }
  }
}

@OcaDeviceClass
private final class Positioned: SwiftOCADevice.OcaWorker {
  override class var classID: OcaClassID {
    OcaClassID(parent: super.classID, authority: OcaClassID.OcaAllianceCompanyID, 3)
  }

  @OcaVectorDeviceProperty(
    xPropertyID: OcaPropertyID("3.1"),
    yPropertyID: OcaPropertyID("3.2"),
    getMethodID: OcaMethodID("3.1"),
    setMethodID: OcaMethodID("3.2")
  )
  var position = OcaVector2D<OcaUint16>(x: 0, y: 0)
}

private actor SettingDelegate: OcaDeviceEventDelegate {
  let object: SwiftOCADevice.OcaGain
  private(set) var count = 0

  init(_ object: SwiftOCADevice.OcaGain) { self.object = object }

  func onEvent(_ event: OcaEvent, parameters: OcaEventParameters) async {
    guard event.emitterONo == object.objectNumber, count < 5 else { return }
    count += 1
    _ = await object.deviceDelegate?.handleCommand(
      setLabel(object, "delegate \(count)"),
      from: RecordingController()
    )
  }

  func onControllerExpiry(_ controller: any OcaController) async {}
}

/// Keeps each reading's parameters, and makes another change while the first is being sent.
private actor ReadingDelegate: OcaDeviceEventDelegate {
  let sensor: SwiftOCADevice.OcaLevelSensor
  private(set) var readings = [OcaEventParameters]()

  init(_ sensor: SwiftOCADevice.OcaLevelSensor) { self.sensor = sensor }

  func onEvent(_ event: OcaEvent, parameters: OcaEventParameters) async {
    guard event.emitterONo == sensor.objectNumber, parameters.propertyID == "4.1" else { return }
    readings.append(parameters)
    if readings.count == 1 { try? await sensor.update(reading: -20) }
  }

  func onControllerExpiry(_ controller: any OcaController) async {}
}

private func setLabel(_ object: SwiftOCADevice.OcaRoot, _ label: String) -> Ocp1Command {
  try! Ocp1Command(
    targetONo: object.objectNumber,
    methodID: "2.9",
    parameters: OcaParameters(encoding: label, format: .ocp1)
  )
}

final class PropertyChangeOrderTests: XCTestCase {
  private var device: OcaDevice!
  private var gain: SwiftOCADevice.OcaGain!
  private let controller = RecordingController()

  override func setUp() async throws {
    device = OcaDevice()
    try await device.initializeDefaultObjects()
    gain = try await SwiftOCADevice.OcaGain(role: "Gain", deviceDelegate: device)
    try await subscribe(to: gain)
  }

  private func subscribe(to object: SwiftOCADevice.OcaRoot) async throws {
    let subscriptionManager = await device.subscriptionManager
    try await XCTUnwrap(subscriptionManager).addSubscription(.subscription2(OcaSubscription2(
      event: OcaEvent(emitterONo: object.objectNumber, eventID: OcaPropertyChangedEventID),
      notificationDeliveryMode: .normal,
      destinationInformation: OcaNetworkAddress()
    )), for: controller)
  }

  @OcaDevice
  private static func set(_ labels: [String], on object: SwiftOCADevice.OcaGain) {
    for label in labels { object.label = label }
  }

  private func values<T: Codable & Sendable>(
    _ type: T.Type,
    of propertyID: OcaPropertyID,
    until isComplete: @escaping @Sendable ([T]) -> Bool
  ) async throws -> [T] {
    _ = await waitUntil { [controller] in
      await (try? controller.values(type, of: propertyID)).map(isComplete) ?? true
    }
    return try await controller.values(type, of: propertyID)
  }

  private func values<T: Codable & Sendable>(
    _ type: T.Type,
    of propertyID: OcaPropertyID,
    count: Int
  ) async throws -> [T] {
    try await values(type, of: propertyID) { $0.count >= count }
  }

  func testChangesMadeByTheDeviceKeepTheirOrder() async throws {
    let labels = (0..<200).map { "\($0)" }
    await Self.set(labels, on: gain)
    let received = try await values(String.self, of: "2.3", count: labels.count)
    XCTAssertEqual(received, labels)
  }

  func testChangesToABoundedPropertyKeepTheirOrder() async throws {
    let gains = (1...100).map { -OcaDB($0) / 2 }
    let gain = gain!
    await { @OcaDevice in for value in gains { gain.gain.value = value } }()
    let received = try await values(OcaDB.self, of: "4.1", count: gains.count)
    XCTAssertEqual(received, gains)
  }

  func testAControllersChangeKeepsItsPlace() async throws {
    var expected = [String]()
    for i in 0..<50 {
      let (first, second, third) = ("\(i).device", "\(i).command", "\(i).after")
      await Self.set([first], on: gain)
      let response = await device.handleCommand(setLabel(gain, second), from: controller)
      XCTAssertEqual(response.statusCode, .ok)
      await Self.set([third], on: gain)
      expected += [first, second, third]
    }
    let received = try await values(String.self, of: "2.3", count: expected.count)
    XCTAssertEqual(received, expected)
  }

  func testAChangeDoesNotComeBetweenTheComponentsOfAnother() async throws {
    let object = try await Positioned(role: "Position", deviceDelegate: device)
    try await subscribe(to: object)
    await controller.set(delay: .milliseconds(2))
    let (device, controller) = (device!, controller)
    for value in stride(from: OcaUint16(1), to: 20, by: 2) {
      let command = try Ocp1Command(
        targetONo: object.objectNumber,
        methodID: "3.2",
        parameters: OcaParameters(encoding: OcaVector2D(x: value, y: value), format: .ocp1)
      )
      async let response = device.handleCommand(command, from: controller)
      try await Task.sleep(for: .milliseconds(1))
      await { @OcaDevice in object.position = OcaVector2D(x: value + 1, y: value + 1) }()
      let status = await response.statusCode
      XCTAssertEqual(status, .ok)
      _ = try await values(OcaUint16.self, of: "3.2", count: Int(value) + 1)
    }
    let values = try await controller.eventData.map {
      try OcaPropertyChangedEventData<OcaUint16>(eventData: .init(data: $0)).propertyValue
    }
    XCTAssertEqual(values.count, 40)
    for index in stride(from: 1, to: values.count, by: 2) {
      XCTAssertEqual(values[index], values[index - 1])
    }
  }

  func testACancelledTaskDoesNotLoseTheChangesOfOthers() async throws {
    let gain = gain!
    await Task { @OcaDevice in
      gain.label = "first"
      withUnsafeCurrentTask { $0?.cancel() }
      try? await gain.notifySubscribers(
        propertyID: "4.1",
        value: OcaDB(-1),
        changeType: .currentChanged
      )
    }.value
    let received = try await values(String.self, of: "2.3", count: 1)
    XCTAssertEqual(received, ["first"])
  }

  func testAnEventDelegateCanChangeTheSameObject() async throws {
    let delegate = SettingDelegate(gain)
    await device.setEventDelegate(delegate)
    await Self.set(["first"], on: gain)
    let received = try await values(String.self, of: "2.3", count: 6)
    XCTAssertEqual(received, ["first"] + (1...5).map { "delegate \($0)" })
  }

  func testALevelSensorsReadingsKeepTheirOrder() async throws {
    let sensor = try await SwiftOCADevice.OcaLevelSensor(role: "Level", deviceDelegate: device)
    try await subscribe(to: sensor)
    let readings = (1...100).map { -OcaDB($0) }
    for index in stride(from: 0, to: readings.count, by: 2) {
      await { @OcaDevice in
        sensor.reading = OcaBoundedPropertyValue(value: readings[index], in: -144...0)
      }()
      try await sensor.update(reading: readings[index + 1])
    }
    let received = try await values(OcaDB.self, of: "4.1") { $0.last == readings.last }
    XCTAssertEqual(received.last, readings.last)
    XCTAssertEqual(received, received.sorted(by: >))
  }

  func testASensorsOldReadingsAreNotSent() async throws {
    let sensor = try await SwiftOCADevice.OcaLevelSensor(role: "Level", deviceDelegate: device)
    try await subscribe(to: sensor)
    await controller.set(delay: .milliseconds(50))
    let updates = await { @OcaDevice in
      (1...100).map { index in
        sensor.reading = OcaBoundedPropertyValue(value: -OcaDB(index), in: -144...0)
        return Task { try await sensor.update(reading: -OcaDB(index) - 0.5) }
      }
    }()
    for update in updates { try await update.value }
    let latest = await sensor.reading.value
    let received = try await values(OcaDB.self, of: "4.1") { $0.last == latest }
    XCTAssertEqual(received.last, latest)
    XCTAssertLessThan(received.count, 10)
  }

  /// The least time that getting each one's OCP.1 parameters takes, of several tries in turn.
  private func encodingTimes(
    _ a: OcaEventParameters,
    _ b: OcaEventParameters
  ) throws -> (Duration, Duration) {
    func time(_ parameters: OcaEventParameters) throws -> Duration {
      try ContinuousClock().measure { for _ in 0..<200 { _ = try parameters.encoded } }
    }
    let times = try (0..<20).map { _ in try (time(a), time(b)) }
    return (times.map(\.0).min()!, times.map(\.1).min()!)
  }

  /// Parameters that the sensor encoded itself are only copied when asked for, where
  /// `Codable` encodes them each time, which takes some 15 times as long.
  func testALevelSensorNeverEncodesReadingsWithCodable() async throws {
    let sensor = try await SwiftOCADevice.OcaLevelSensor(role: "Level", deviceDelegate: device)
    let delegate = ReadingDelegate(sensor)
    await device.setEventDelegate(delegate)

    // sent at once; the delegate then makes another, which is queued behind it
    try await sensor.update(reading: -10)
    _ = await waitUntil { await delegate.readings.count == 2 }
    // the setter always queues
    await { @OcaDevice in
      sensor.reading = OcaBoundedPropertyValue(value: -30, in: -144...0)
    }()
    _ = await waitUntil { await delegate.readings.count == 3 }

    let readings = await delegate.readings
    XCTAssertEqual(readings.count, 3)
    for (reading, value) in zip(readings, [OcaDB(-10), -20, -30]) {
      let codable = OcaEventParameters(OcaPropertyChangedEventData(
        propertyID: "4.1",
        propertyValue: value,
        changeType: .currentChanged
      ))
      XCTAssertEqual(try reading.encoded, try codable.encoded)
      let (readingTime, codableTime) = try encodingTimes(reading, codable)
      XCTAssertLessThan(readingTime * 2, codableTime, "\(value) dB was encoded with Codable")
    }
  }

  func testAnObjectThatIsRemovedNotifiesOfNothingMore() async throws {
    await controller.set(delay: .milliseconds(5))
    await Self.set((0..<50).map { "\($0)" }, on: gain)
    try await device.deregister(object: gain)
    let next = try await SwiftOCADevice.OcaGain(
      objectNumber: gain.objectNumber,
      role: "Next",
      deviceDelegate: device
    )
    try await subscribe(to: next)
    try await Task.sleep(for: .milliseconds(20))
    let before = await controller.eventData.count
    try await Task.sleep(for: .milliseconds(100))
    let after = await controller.eventData.count
    XCTAssertEqual(after, before)
  }
}
