//
// Copyright (c) 2023 PADL Software Pty Ltd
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

public enum OcaSubscriptionManagerState: OcaUint8, Codable, Sendable, CaseIterable {
  case normal = 1
  case eventsDisabled = 2
}

@OcaClass
open class OcaSubscriptionManager: OcaManager, @unchecked Sendable {
  override open class var classID: OcaClassID { OcaClassID("1.3.4") }
  override open class var classVersion: OcaClassVersionNumber { 3 }

  public static let NotificationsDisabledEventID = OcaEventID(defLevel: 3, eventIndex: 1)
  public static let SynchronizeStateEventID = OcaEventID(defLevel: 3, eventIndex: 2)

  override open class var eventDataTypes: [OcaEventID: any (Codable & Sendable).Type] {
    super.eventDataTypes.merging([
      NotificationsDisabledEventID: OcaEmptyEventData.self,
      SynchronizeStateEventID: OcaObjectListEventData.self,
    ]) { _, new in new }
  }

  @OcaProperty(propertyID: OcaPropertyID("3.1"))
  public var state: OcaProperty<OcaSubscriptionManagerState>.PropertyValue

  convenience init() {
    self.init(objectNumber: OcaSubscriptionManagerONo)
  }

  public typealias AddSubscriptionParameters = OcaSubscription

  public struct RemoveSubscriptionParameters: OcaParametersReflectable {
    public let event: OcaEvent
    public let subscriber: OcaMethod

    public init(event: OcaEvent, subscriber: OcaMethod) {
      self.event = event
      self.subscriber = subscriber
    }
  }

  public typealias AddPropertyChangeSubscriptionParameters = OcaPropertyChangeSubscription

  public struct RemovePropertyChangeSubscriptionParameters: OcaParametersReflectable {
    public let emitter: OcaONo
    public let property: OcaPropertyID
    public let subscriber: OcaMethod

    public init(emitter: OcaONo, property: OcaPropertyID, subscriber: OcaMethod) {
      self.emitter = emitter
      self.property = property
      self.subscriber = subscriber
    }
  }

  @OcaMethod(
    "3.1", name: "AddSubscription", parameters: AddSubscriptionParameters.self, deprecated: true
  )
  func addSubscription(
    event: OcaEvent,
    subscriber: OcaMethod,
    subscriberContext: OcaBlob,
    notificationDeliveryMode: OcaNotificationDeliveryMode,
    destinationInformation: OcaNetworkAddress
  ) async throws

  @OcaMethod(
    "3.2", name: "RemoveSubscription", parameters: RemoveSubscriptionParameters.self, deprecated: true
  )
  func removeSubscription(event: OcaEvent, subscriber: OcaMethod) async throws

  @OcaMethod("3.3", name: "DisableNotifications")
  func disableNotifications() async throws

  @OcaMethod("3.4", name: "ReEnableNotifications")
  func reEnableNotifications() async throws

  @OcaMethod(
    "3.5",
    name: "AddPropertyChangeSubscription",
    parameters: AddPropertyChangeSubscriptionParameters.self,
    deprecated: true
  )
  func addPropertyChangeSubscription(
    emitter: OcaONo,
    property: OcaPropertyID,
    subscriber: OcaMethod,
    subscriberContext: OcaBlob,
    notificationDeliveryMode: OcaNotificationDeliveryMode,
    destinationInformation: OcaNetworkAddress
  ) async throws

  @OcaMethod(
    "3.6",
    name: "RemovePropertyChangeSubscription",
    parameters: RemovePropertyChangeSubscriptionParameters.self,
    deprecated: true
  )
  func removePropertyChangeSubscription(
    emitter: OcaONo,
    property: OcaPropertyID,
    subscriber: OcaMethod
  ) async throws

  @OcaMethod("3.7", name: "GetMaximumSubscriberContextLength", resultNames: ["Max"], deprecated: true)
  func getMaximumSubscriberContextLength() async throws -> OcaUint16

  public typealias AddSubscription2Parameters = OcaSubscription2
  public typealias RemoveSubscription2Parameters = OcaSubscription2
  public typealias AddPropertyChangeSubscription2Parameters = OcaPropertyChangeSubscription2
  public typealias RemovePropertyChangeSubscription2Parameters = OcaPropertyChangeSubscription2

  @OcaMethod("3.8", name: "AddSubscription2", parameters: AddSubscription2Parameters.self)
  func addSubscription2(
    event: OcaEvent,
    notificationDeliveryMode: OcaNotificationDeliveryMode,
    destinationInformation: OcaNetworkAddress
  ) async throws

  @OcaMethod("3.9", name: "RemoveSubscription2", parameters: RemoveSubscription2Parameters.self)
  func removeSubscription2(
    event: OcaEvent,
    notificationDeliveryMode: OcaNotificationDeliveryMode,
    destinationInformation: OcaNetworkAddress
  ) async throws

  @OcaMethod(
    "3.10",
    name: "AddPropertyChangeSubscription2",
    parameters: AddPropertyChangeSubscription2Parameters.self
  )
  func addPropertyChangeSubscription2(
    emitter: OcaONo,
    property: OcaPropertyID,
    notificationDeliveryMode: OcaNotificationDeliveryMode,
    destinationInformation: OcaNetworkAddress
  ) async throws

  @OcaMethod(
    "3.11",
    name: "RemovePropertyChangeSubscription2",
    parameters: RemovePropertyChangeSubscription2Parameters.self
  )
  func removePropertyChangeSubscription2(
    emitter: OcaONo,
    property: OcaPropertyID,
    notificationDeliveryMode: OcaNotificationDeliveryMode,
    destinationInformation: OcaNetworkAddress
  ) async throws

  public typealias AddSubscription2ListParameters = OcaSubscription2List
  public typealias RemoveSubscription2ListParameters = OcaSubscription2List
  public typealias AddPropertyChangeSubscription2ListParameters = OcaPropertyChangeSubscription2List
  public typealias RemovePropertyChangeSubscription2ListParameters =
    OcaPropertyChangeSubscription2List

  @OcaMethod(
    "3.12",
    name: "AddSubscription2List",
    parameters: AddSubscription2ListParameters.self,
    resultNames: ["Statuses"]
  )
  func addSubscription2List(
    events: [OcaEvent],
    notificationDeliveryMode: OcaNotificationDeliveryMode,
    destinationInformation: OcaNetworkAddress
  ) async throws -> [OcaStatus]

  @OcaMethod(
    "3.13",
    name: "RemoveSubscription2List",
    parameters: RemoveSubscription2ListParameters.self
  )
  func removeSubscription2List(
    events: [OcaEvent],
    notificationDeliveryMode: OcaNotificationDeliveryMode,
    destinationInformation: OcaNetworkAddress
  ) async throws

  @OcaMethod(
    "3.14",
    name: "AddPropertyChangeSubscription2List",
    parameters: AddPropertyChangeSubscription2ListParameters.self,
    resultNames: ["Statuses"]
  )
  func addPropertyChangeSubscription2List(
    emitters: [OcaONo],
    properties: [OcaPropertyID],
    notificationDeliveryMode: OcaNotificationDeliveryMode,
    destinationInformation: OcaNetworkAddress
  ) async throws -> [OcaStatus]

  @OcaMethod(
    "3.15",
    name: "RemovePropertyChangeSubscription2List",
    parameters: RemovePropertyChangeSubscription2ListParameters.self
  )
  func removePropertyChangeSubscription2List(
    emitters: [OcaONo],
    properties: [OcaPropertyID],
    notificationDeliveryMode: OcaNotificationDeliveryMode,
    destinationInformation: OcaNetworkAddress
  ) async throws
}
