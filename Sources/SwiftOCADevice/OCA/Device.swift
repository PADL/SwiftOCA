//
// Copyright (c) 2023-2026 PADL Software Pty Ltd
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

import AsyncAlgorithms
import AsyncExtensions
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Logging
@_spi(SwiftOCAPrivate) import SwiftOCA
import Synchronization

/// Event parameters that are encoded on demand, in the format of whichever controller
/// receives them, so a recipient that only needs the event never pays for encoding
/// them. Encoding happens on each access: a controller's fan-out encodes once for all
/// of its own subscriptions, so there is little to memoise and nothing here needs
/// synchronising.
public struct OcaEventParameters: Sendable {
  private let _encode: @Sendable (OcaParameterFormat) throws -> OcaEncodedEventData

  /// The property a property-changed event refers to, if known; lets a controller
  /// filter per-property subscriptions without decoding the parameters.
  public let propertyID: OcaPropertyID?

  init(
    _ encode: @escaping @Sendable (OcaParameterFormat) throws -> OcaEncodedEventData,
    propertyID: OcaPropertyID?
  ) {
    _encode = encode
    self.propertyID = propertyID
  }

  init(_ value: OcaPropertyChangedEventData<some Codable & Sendable>) {
    self.init(
      { try OcaEventDataCoding.encodeEventData(value, format: $0) },
      propertyID: value.propertyID
    )
  }

  init(_ value: some Codable & Sendable) {
    self.init({ try OcaEventDataCoding.encodeEventData(value, format: $0) }, propertyID: nil)
  }

  /// Pre-encoded OCP.1 parameters. A property-changed event's property ID is read from
  /// the encoding so per-property filtering still works.
  init(_ encoded: Data, event: OcaEvent? = nil) {
    let propertyID: OcaPropertyID? = if event?.eventID == OcaPropertyChangedEventID {
      try? OcaEventDataCoding.propertyID(from: encoded, format: .ocp1)
    } else {
      nil
    }
    self.init({ format in
      guard format == .ocp1 || encoded.isEmpty else {
        throw Ocp1Error.unsupportedControlProtocol
      }
      return try OcaEncodedEventData(encoded, format: format)
    }, propertyID: propertyID)
  }

  /// Pre-encoded OCP.1 parameters together with the value they encode, for a sender that
  /// encodes its own OCP.1 bytes: OCP.1 keeps those bytes, and any other protocol encodes
  /// from the value on demand, so only a controller speaking one pays for it.
  init<T: Codable & Sendable>(_ encoded: Data, value: OcaPropertyChangedEventData<T>) {
    self.init({ format in
      switch format {
      case .ocp1:
        return .ocp1(encoded)
      case .ocp2:
        return try OcaEventDataCoding.encodeEventData(value, format: format)
      }
    }, propertyID: value.propertyID)
  }

  /// OCP.1 encoding of the parameters
  public var encoded: Data {
    get throws { try encoded(as: .ocp1) }
  }

  /// The parameters in `format`, encoded on each access.
  public func encoded(as format: OcaParameterFormat = .ocp1) throws -> Data {
    try _encode(format).data
  }

  /// The parameters in `format`, as a notification carries them: OCP.2 data stays a
  /// JSON value until the PDU is serialised.
  package func encodedEventData(as format: OcaParameterFormat) throws -> OcaEncodedEventData {
    try _encode(format)
  }

  /// The ID of the property that changed; throws for any event but PropertyChanged.
  public var changedPropertyID: OcaPropertyID {
    get throws {
      guard let propertyID else { throw Ocp1Error.unhandledEvent }
      return propertyID
    }
  }
}

public protocol OcaDeviceEventDelegate: AnyObject, Sendable {
  /// Called as the command that made the change is carried out. Do not await another command from
  /// the same controller here, such as over the same `OcaLocalConnection`: it waits for this one.
  func onEvent(
    _ event: OcaEvent,
    parameters: OcaEventParameters
  ) async

  func onControllerExpiry(_ controller: OcaController) async
}

/// Answers the commands sent to a device in place of the device's own objects, as a proxy
/// for another device does.
package protocol OcaCommandForwarder: AnyObject, Sendable {
  /// What it throws is answered as if one of the device's own objects had thrown it.
  func forward(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async throws -> Ocp1Response

  /// The controller has gone, and what is held for it can be let go.
  func didExpire(controller: any OcaController) async
}

@globalActor
public actor OcaDevice {
  public nonisolated static let DefaultTimeout = Duration.seconds(5)
  public static let shared = OcaDevice()

  public private(set) var rootBlock: OcaBlock<OcaRoot>!
  public private(set) var subscriptionManager: OcaSubscriptionManager!
  public private(set) var deviceManager: OcaDeviceManager!
  public private(set) var securityManager: OcaSecurityManager!
  #if NonEmbeddedBuild
  /// The class manager, if the device has made one (`OcaClassManager(deviceDelegate:)`).
  public private(set) var classManager: OcaClassManager?
  #endif

  /// Every manager of the device: the device manager, then those its `Managers` lists.
  public var managers: [OcaManager] {
    get async {
      guard let deviceManager else { return [] }
      return await [deviceManager] + deviceManager.managers.compactMap { descriptor in
        descriptor.objectNumber == deviceManager.objectNumber ? nil : objects[descriptor.objectNumber] as? OcaManager
      }
    }
  }

  /// Every object registered with the device, by object number.
  public internal(set) var objects = [OcaONo: OcaRoot]()
  var nextObjectNumber: OcaONo = OcaMaximumReservedONo + 1
  var endpoints = [OcaDeviceEndpoint]()
  var logger = Logger(label: "com.padl.SwiftOCADevice")
  /// open `withCoalescedNotifications` scopes, and the notifications pending while any is
  /// open or while those of an earlier one are still being sent
  private var coalescingScopes = 0
  private var isSendingPendingNotifications = false
  private var pendingNotifications = OcaPendingNotifications()

  weak var eventDelegate: OcaDeviceEventDelegate?
  private var commandForwarder: (any OcaCommandForwarder)?
  #if NonEmbeddedBuild
  weak var datasetStorageProvider: OcaDatasetStorageProvider?
  #endif

  public func allocateObjectNumber() -> OcaONo {
    while objects[nextObjectNumber] != nil {
      nextObjectNumber += 1
    }

    defer { nextObjectNumber += 1 }
    return nextObjectNumber
  }

  public func initializeDefaultObjects(
    deviceManager: OcaDeviceManager? = nil,
    securityManager: OcaSecurityManager? = nil
  ) async throws {
    rootBlock = try await OcaBlock(
      objectNumber: OcaRootBlockONo,
      role: "",
      deviceDelegate: self,
      addToRootBlock: false
    )
    subscriptionManager = try await OcaSubscriptionManager(deviceDelegate: self)
    if let securityManager {
      self.securityManager = securityManager
    } else {
      self.securityManager = try await OcaSecurityManager(deviceDelegate: self)
    }
    Task { @OcaDevice in await rootBlock.type = 1 }
    if let deviceManager {
      self.deviceManager = deviceManager
    } else {
      self.deviceManager = try await OcaDeviceManager(deviceDelegate: self)
    }
    // managers registered before the device manager existed missed being listed
    for object in objects.values.sorted(by: { $0.objectNumber < $1.objectNumber }) {
      await _addManagerDescriptor(for: object)
    }
  }

  /// Has `commandForwarder` answer every command from here on. The device keeps it, as its own
  /// objects are not to answer once it is gone.
  package func set(commandForwarder: any OcaCommandForwarder) {
    self.commandForwarder = commandForwarder
  }

  public func add(endpoint: OcaDeviceEndpoint) async throws {
    guard !endpoints.contains(where: { $0 === endpoint })
    else {
      throw Ocp1Error.endpointAlreadyRegistered
    }
    endpoints.append(endpoint)
  }

  public func remove(endpoint: OcaDeviceEndpoint) async throws {
    guard endpoints.contains(where: { $0 === endpoint })
    else {
      throw Ocp1Error.endpointNotRegistered
    }
    endpoints.removeAll { $0 === endpoint }
    // its controllers are no longer the device's to notify
    for controller in await endpoint.controllers {
      await subscriptionManager?.removeSubscriptions(of: controller)
    }
  }

  public func unlockAll(controller: OcaController) async {
    if let lockManager = resolve(objectNumber: OcaLockManagerONo) as? OcaLockManager {
      await lockManager.remove(controller: controller)
    }
    for object in objects.values {
      try? await object.unlock(from: controller)
    }
  }

  /// Lets go of what the device holds for a controller whose connection has gone: its
  /// subscriptions, its locks, both released by the time this returns, and its dataset
  /// I/O sessions; the event delegate is told. An endpoint outside this package calls it
  /// when a controller leaves.
  public func expire(controller: OcaController) async {
    await subscriptionManager?.removeSubscriptions(of: controller)
    Task { await eventDelegate?.onControllerExpiry(controller) }
    #if NonEmbeddedBuild
    Task {
      for dataset in objects.values.compactMap({
        $0 as? OcaDataset
      }) {
        await dataset.expireIOSessionHandles(controller: controller)
      }
    }
    #endif
    await unlockAll(controller: controller)
    await commandForwarder?.didExpire(controller: controller)
  }

  public func register(object: some OcaRoot, addToRootBlock: Bool = true) async throws {
    precondition(
      object.objectNumber != OcaInvalidONo,
      "cannot register object with invalid ONo"
    )
    guard objects[object.objectNumber] == nil else {
      logger
        .warning(
          "attempted to register duplicate object \(object), existing object \(objects[object.objectNumber]!)"
        )
      throw Ocp1Error.duplicateObject(object.objectNumber)
    }
    objects[object.objectNumber] = object
    if addToRootBlock {
      precondition(object.objectNumber != OcaRootBlockONo)
      try await rootBlock.add(actionObject: object)
    }
    await _addManagerDescriptor(for: object)
    #if NonEmbeddedBuild
    if let object = object as? OcaClassManager { classManager = object }
    await classManager?.didRegister(object: object)
    #endif
    await (object as? any OcaRegistrationObserving)?.didRegister()
  }

  private func _addManagerDescriptor(for object: OcaRoot) async {
    guard object is OcaManager, let deviceManager, deviceManager != object else { return }
    let classIdentification = await object.objectIdentification.classIdentification
    await deviceManager.add(managerDescriptor: OcaManagerDescriptor(
      objectNumber: object.objectNumber,
      name: object.role,
      classID: classIdentification.classID,
      classVersion: classIdentification.classVersion
    ))
  }

  public func deregister(objectNumber: OcaONo) async throws {
    guard let object = objects[objectNumber] else {
      throw Ocp1Error.invalidObject(objectNumber)
    }
    try await deregister(object: object)
  }

  public func deregister(object: some OcaRoot) async throws {
    precondition(object != deviceManager)
    precondition(object != subscriptionManager)
    precondition(
      object.objectNumber != OcaInvalidONo,
      "cannot deregister object with invalid ONo"
    )
    precondition(
      objects[object.objectNumber] != nil,
      "this object was not registered with this device"
    )
    if object is OcaManager, let deviceManager, deviceManager != object {
      await deviceManager.removeManagerDescriptor(objectNumber: object.objectNumber)
    }
    if let object = object as? OcaOwnable,
       let owner = await objects[object.owner] as? any OcaBlockContainer
    {
      try await owner.delete(member: object)
    }
    objects[object.objectNumber] = nil
    await object.discardPendingChanges()
    await subscriptionManager?.removeSubscriptions(to: object.objectNumber)
    #if NonEmbeddedBuild
    await classManager?.didDeregister(object: object)
    if object === classManager { classManager = nil }
    #endif
    await (object as? any OcaRegistrationObserving)?.didDeregister()
  }

  #if NonEmbeddedBuild
  /// Sends an object one of its methods with OCP.2 parameters, as `controller` would over
  /// OCP.2, for a bridge to another control protocol: the device decodes the parameters
  /// and makes its access and lock checks as for any controller's command.
  public func send(
    _ methodID: OcaMethodID,
    to objectNumber: OcaONo,
    ocp2Parameters parameters: [String: Any] = [:],
    from controller: any OcaController
  ) async -> (status: OcaStatus, parameters: [String: any Sendable]?) {
    // a handle only names the response on the wire, which this one never goes on; the
    // largest is one no controller's count reaches
    let command = Ocp1Command(
      handle: .max,
      targetONo: objectNumber,
      methodID: methodID,
      parameters: OcaParameters(ocp2Parameters: parameters)
    )
    let response = await handleCommand(command, from: controller)
    return (response.statusCode, response.parameters.ocp2Parameters)
  }
  #endif

  public func handleCommand(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async -> Ocp1Response {
    let object = commandForwarder == nil ? objects[command.targetONo] : nil

    do {
      if let commandForwarder {
        return try await commandForwarder.forward(command, from: controller)
      }

      guard let object else {
        throw Ocp1Error.status(.badONo)
      }

      // the response format comes from the controller, which knows the protocol it
      // speaks; nothing is carried implicitly
      if command.methodID.defLevel > 1,
         let peerToPeerObject = object as? any OcaGroupPeerToPeerMember
      {
        return try await peerToPeerObject.handleCommandForEachPeerToPeerMember(
          command,
          from: controller
        )
      } else {
        return try await object.handleCommand(command, from: controller)
      }
    } catch let Ocp1Error.status(status) {
      return .init(responseSize: 0, handle: command.handle, statusCode: status)
    } catch Ocp1Error.invalidProxyMethodResponse {
      return .init(responseSize: 0, handle: command.handle, statusCode: .invalidRequest)
    } catch Ocp1Error.nilNotEncodable {
      return .init(responseSize: 0, handle: command.handle, statusCode: .processingFailed)
    } catch Ocp1Error.invalidObject {
      return .init(responseSize: 0, handle: command.handle, statusCode: .badONo)
    } catch Ocp1Error.responseTimeout {
      return .init(responseSize: 0, handle: command.handle, statusCode: .timeout)
    } catch Ocp1Error.noDatasetStorageProvider {
      // constructing, storing or applying a dataset on a device that cannot hold one
      return .init(responseSize: 0, handle: command.handle, statusCode: .notImplemented)
    } catch {
      // not its parameters, which may hold a key
      let target = object.map { "\($0)" } ?? "object \(command.targetONo)"
      logger.warning(
        "failed to handle method \(command.methodID) on \(target) from controller \(controller): \(error)"
      )
      return .init(responseSize: 0, handle: command.handle, statusCode: .deviceError)
    }
  }

  /// Resets the device, for a controller that has its key. A forwarder's device is not this one.
  func reset(key: Data, from controller: any OcaController) async throws {
    guard commandForwarder == nil else { throw Ocp1Error.status(.notImplemented) }
    try await deviceManager.reset(key: key, from: controller)
  }

  public func notifySubscribers(
    _ event: OcaEvent,
    parameters: OcaPropertyChangedEventData<some Codable & Sendable>
  ) async throws {
    try await _notifySubscribers(event, parameters: OcaEventParameters(parameters))
  }

  /// `parameters` is any event-specific data structure; it is encoded per controller.
  public func notifySubscribers(
    _ event: OcaEvent,
    eventData parameters: some Codable & Sendable
  ) async throws {
    try await _notifySubscribers(event, parameters: OcaEventParameters(parameters))
  }

  /// OCP.1-encoded parameters; OCP.2 controllers cannot be notified from these unless
  /// they are empty.
  public func notifySubscribers(
    _ event: OcaEvent,
    parameters: Data
  ) async throws {
    try await _notifySubscribers(event, parameters: OcaEventParameters(parameters, event: event))
  }

  /// OCP.1-encoded parameters and the value they encode, for a sender that encodes its own
  /// OCP.1 bytes: OCP.2 controllers are encoded for from the value, rather than missing out.
  public func notifySubscribers<T: Codable & Sendable>(
    _ event: OcaEvent,
    parameters: Data,
    value: OcaPropertyChangedEventData<T>
  ) async throws {
    try await _notifySubscribers(event, parameters: OcaEventParameters(parameters, value: value))
  }

  func notifySubscribers(_ event: OcaEvent) async throws {
    try await _notifySubscribers(event, parameters: OcaEventParameters(Data(), event: event))
  }

  /// Holds the notifications this device raises while `body` runs, and sends them when it
  /// returns: each controller gets its own in order, in as few PDUs as possible. Keep
  /// `body` short, as notifications raised by other tasks meanwhile are held too.
  public func withCoalescedNotifications<T>(
    isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> T
  ) async rethrows -> T {
    await beginCoalescingNotifications()
    let result: T
    do {
      result = try await body()
    } catch {
      await endCoalescingNotifications()
      throw error
    }
    await endCoalescingNotifications()
    return result
  }

  private func beginCoalescingNotifications() {
    coalescingScopes += 1
  }

  private func endCoalescingNotifications() async {
    coalescingScopes -= 1
    // one sender at a time: what is raised while it sends stays pending and follows in order
    guard !isSendingPendingNotifications else { return }
    isSendingPendingNotifications = true
    while !pendingNotifications.isEmpty {
      await pendingNotifications.pop().send(logger: logger)
    }
    isSendingPendingNotifications = false
  }

  /// Parameters are only encoded for a recipient that asks for them: the event delegate on
  /// demand, and controllers only if one is subscribed to the emitter. Most property changes
  /// have neither, e.g. every structural change made while a device builds its object tree,
  /// so `makeParameters` is only called for one that does.
  private func _notifySubscribers(
    _ event: OcaEvent,
    parameters makeParameters: @autoclosure () -> OcaEventParameters
  ) async throws {
    // if we are using a custom device manager, it may set properties prior to the subscription
    // manager being initialized
    assert(deviceManager == nil || subscriptionManager != nil)

    if let eventDelegate {
      await eventDelegate.onEvent(event, parameters: makeParameters())
    }

    guard let subscriptionManager else { return }

    let state = await subscriptionManager.state
    switch state {
    case .eventsDisabled:
      await subscriptionManager
        .enqueueObjectChangedWhilstNotificationsDisabled(event.emitterONo)
      fallthrough
    case .normal:
      var subscribers = await subscriptionManager.subscribers(to: event.emitterONo)
      if state != .normal { subscribers.removeAll { !$0.controller.flags.contains(.isInternal) } }
      guard !subscribers.isEmpty else { return }
      let parameters = makeParameters()
      let logger = logger
      if coalescingScopes > 0 || isSendingPendingNotifications {
        // pending until the scope ends; only lightweight notifications are sent now
        subscribers = subscribers.compactMap { subscriber in
          do {
            guard try pendingNotifications.push(
              event,
              parameters: parameters,
              subscriptions: subscriber.subscriptions,
              for: subscriber.controller
            ) else { return nil }
            return .init(
              controller: subscriber.controller,
              subscriptions: subscriber.subscriptions
                .filter { $0.notificationDeliveryMode == .lightweight }
            )
          } catch {
            logger.warning("failed to notify \(subscriber.controller) of \(event): \(error)")
            return nil
          }
        }
        guard !subscribers.isEmpty else { return }
      }
      if subscribers.count == 1 {
        await subscribers[0].notify(event, parameters: parameters, logger: logger)
        return
      }
      await withDiscardingTaskGroup { group in
        for subscriber in subscribers {
          group.addTask {
            await subscriber.notify(event, parameters: parameters, logger: logger)
          }
        }
      }
    }
  }

  public func setEventDelegate(_ eventDelegate: OcaDeviceEventDelegate) {
    self.eventDelegate = eventDelegate
  }

  #if NonEmbeddedBuild
  public func setDatasetStorageProvider(
    _ storageProvider: OcaDatasetStorageProvider
  ) {
    datasetStorageProvider = storageProvider
  }
  #endif

  public func resolve<T: OcaRoot>(objectNumber: OcaONo) -> T? {
    objects[objectNumber] as? T
  }

  public func resolve<T: OcaRoot>(objectIdentification: OcaObjectIdentification) async -> T? {
    guard let object: T = resolve(objectNumber: objectIdentification.oNo) else {
      return nil
    }

    var classID: OcaClassID? = objectIdentification.classIdentification.classID

    repeat {
      var classVersion = OcaRoot.classVersion

      repeat {
        let id = OcaClassIdentification(classID: classID!, classVersion: classVersion)

        if await id == object.objectIdentification.classIdentification {
          return object
        }

        classVersion = classVersion - 1
      } while classVersion != 0

      classID = classID?.parent
    } while classID != nil

    return nil
  }
}
