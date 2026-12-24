//
// Copyright (c) 2026 PADL Software Pty Ltd
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
import XCTest

/// Records what it is sent, in order.
private actor RecordingController: OcaControllerLightweightNotifying {
  enum Sent: Equatable {
    case event(OcaONo)
    case exception(OcaEvent, Ocp1Notification2ExceptionData)
    case other

    var isException: Bool {
      if case .exception = self { true } else { false }
    }
  }

  nonisolated let flags: OcaControllerFlags
  private(set) var sent = [Sent]()
  private(set) var lightweightSent = [Sent]()

  init(flags: OcaControllerFlags = []) {
    self.flags = flags
  }

  private func record(_ message: Ocp1Message) -> Sent {
    guard let notification = message as? Ocp1Notification2 else { return .other }
    do {
      try notification.throwIfException()
      return .event(notification.event.emitterONo)
    } catch let Ocp1Error.exception(exception) {
      return .exception(notification.event, exception)
    } catch {
      return .other
    }
  }

  /// Waits to be sent this many, as `deregister` does not wait for its subscribers to be told.
  func wait(forExceptions count: Int, lightweight: Int = 0) async {
    let areSent = await waitUntil {
      let (sent, lightweightSent) = await (self.sent, self.lightweightSent)
      return sent.filter(\.isException).count >= count &&
        lightweightSent.filter(\.isException).count >= lightweight
    }
    XCTAssertTrue(areSent, "not told that the object was deleted")
  }

  func sendMessages(_ messages: [Ocp1Message], type messageType: OcaMessageType) async throws {
    sent.append(contentsOf: messages.map(record))
  }

  func sendMessage(
    _ message: Ocp1Message,
    type messageType: OcaMessageType,
    to destinationAddress: OcaNetworkAddress
  ) async throws {
    lightweightSent.append(record(message))
  }
}

/// An object's subscriptions go with it when it is deregistered, and its subscribers are told.
final class DeregistrationSubscriptionTests: XCTestCase {
  private static let oNo: OcaONo = 0x0001_0700
  /// Not PropertyChanged: the object no longer has an owner as it goes, which it announces in
  /// a task of its own, and so may or may not in time.
  private static let event = OcaEvent(
    emitterONo: oNo,
    eventID: OcaEventID(defLevel: 100, eventIndex: 1)
  )
  private static let propertyChanged = OcaEvent(
    emitterONo: oNo,
    eventID: OcaPropertyChangedEventID
  )

  private static func deleted(_ event: OcaEvent = event) -> RecordingController.Sent {
    .exception(event, Ocp1Notification2ExceptionData(
      exceptionType: .objectDeleted,
      tryAgain: false,
      exceptionData: OcaBlob()
    ))
  }

  private func makeDevice() async throws
    -> (OcaDevice, SwiftOCADevice.OcaSubscriptionManager)
  {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    try await register(on: device)
    let manager = await device.subscriptionManager
    return try (device, XCTUnwrap(manager))
  }

  private func register(on device: OcaDevice) async throws {
    _ = try await SwiftOCADevice.OcaBlock<SwiftOCADevice.OcaRoot>(
      objectNumber: Self.oNo,
      role: "Deleted",
      deviceDelegate: device,
      addToRootBlock: true
    )
  }

  private func subscription(
    to event: OcaEvent = event,
    mode: OcaNotificationDeliveryMode = .normal
  ) -> OcaSubscriptionManagerSubscription {
    .subscription2(OcaSubscription2(
      event: event,
      notificationDeliveryMode: mode,
      destinationInformation: OcaNetworkAddress()
    ))
  }

  private func propertySubscription(_ property: OcaPropertyID)
    -> OcaSubscriptionManagerSubscription
  {
    .propertyChangeSubscription2(OcaPropertyChangeSubscription2(
      emitter: Self.oNo,
      property: property,
      notificationDeliveryMode: .normal,
      destinationInformation: OcaNetworkAddress()
    ))
  }

  func testSubscriptionsAreDroppedAndTheirSubscriberTold() async throws {
    let (device, manager) = try await makeDevice()
    let controller = RecordingController()
    for subscription in [
      subscription(),
      propertySubscription(OcaPropertyID("1.6")),
      propertySubscription(OcaPropertyID("2.2")),
      subscription(mode: .lightweight),
      subscription(to: OcaEvent(
        emitterONo: OcaRootBlockONo,
        eventID: OcaPropertyChangedEventID
      )),
    ] {
      try await manager.addSubscription(subscription, for: controller)
    }

    try await device.deregister(objectNumber: Self.oNo)

    let remaining = await manager.subscriptionCount(for: controller)
    XCTAssertEqual(remaining, 1, "only that to the root block is left")
    await controller.wait(forExceptions: 2, lightweight: 1)
    // told once of each event, after the block it was in says that it has gone
    let sent = await controller.sent
    let block = try XCTUnwrap(sent.firstIndex(of: .event(OcaRootBlockONo)))
    for deleted in [Self.deleted(), Self.deleted(Self.propertyChanged)] {
      XCTAssertEqual(sent.filter { $0 == deleted }.count, 1)
      XCTAssertEqual(sent[block...].filter { $0 == deleted }.count, 1)
    }
    let lightweightSent = await controller.lightweightSent
    XCTAssertEqual(lightweightSent, [Self.deleted()])
  }

  /// EV1 has no notification that says so.
  func testAnEv1SubscriptionIsDroppedInSilence() async throws {
    let (device, manager) = try await makeDevice()
    let controller = RecordingController()
    // by whose exception it is known when the other's would have come
    try await manager.addSubscription(subscription(to: Self.propertyChanged), for: controller)
    try await manager.addSubscription(.subscription(OcaSubscription(
      event: Self.event,
      subscriber: OcaMethod(oNo: 1055, methodID: OcaMethodID("1.1")),
      subscriberContext: OcaBlob(),
      notificationDeliveryMode: .normal,
      destinationInformation: OcaNetworkAddress()
    )), for: controller)

    try await device.deregister(objectNumber: Self.oNo)

    let remaining = await manager.subscriptionCount(for: controller)
    XCTAssertEqual(remaining, 0)
    await controller.wait(forExceptions: 1)
    let sent = await controller.sent.filter { $0 != .event(Self.oNo) }
    XCTAssertEqual(sent, [Self.deleted(Self.propertyChanged)])
  }

  func testAnotherObjectWithTheNumberHasNoSubscribers() async throws {
    let (device, manager) = try await makeDevice()
    let controller = RecordingController()
    try await manager.addSubscription(subscription(), for: controller)
    try await device.deregister(objectNumber: Self.oNo)
    await controller.wait(forExceptions: 1)
    try await register(on: device)

    try await device.notifySubscribers(Self.event, parameters: Data())
    var sent = await controller.sent
    XCTAssertEqual(sent, [Self.deleted()])

    // until it asks for them
    try await manager.addSubscription(subscription(), for: controller)
    try await device.notifySubscribers(Self.event, parameters: Data())
    sent = await controller.sent
    XCTAssertEqual(sent, [Self.deleted(), .event(Self.oNo)])
  }

  func testInAScopeItFollowsTheObjectsLastEvents() async throws {
    let (device, manager) = try await makeDevice()
    let controller = RecordingController()
    try await manager.addSubscription(subscription(), for: controller)

    try await device.withCoalescedNotifications {
      try await device.notifySubscribers(Self.event, parameters: Data())
      try await device.deregister(objectNumber: Self.oNo)
      let held = await controller.sent
      XCTAssertEqual(held, [], "a notification was sent before the scope ended")
    }

    await controller.wait(forExceptions: 1)
    let sent = await controller.sent
    XCTAssertEqual(sent, [.event(Self.oNo), Self.deleted()])
  }

  /// SynchronizeState then says that the object has changed, and asking of it that it has gone.
  func testWhileNotificationsAreDisabledItIsAnObjectThatHasChanged() async throws {
    let (device, manager) = try await makeDevice()
    let remote = RecordingController()
    let bridge = RecordingController(flags: .isInternal)
    for controller in [remote, bridge] {
      try await manager.addSubscription(subscription(), for: controller)
    }

    await { @OcaDevice in manager.state = .eventsDisabled }()
    try await device.deregister(objectNumber: Self.oNo)

    await bridge.wait(forExceptions: 1)
    var sent = await remote.sent
    XCTAssertEqual(sent, [])
    sent = await bridge.sent
    XCTAssertEqual(sent, [Self.deleted()])
    let changed = await manager.objectsChangedWhilstNotificationsDisabled
    XCTAssertTrue(changed.contains(Self.oNo))
    let remaining = await manager.subscriptionCount(for: remote)
    XCTAssertEqual(remaining, 0)
  }
}
