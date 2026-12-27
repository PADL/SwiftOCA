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

#if NonEmbeddedBuild
import Logging
@_spi(SwiftOCAPrivate) import SwiftOCA
import SwiftOCADevice

/// Serves a device to controllers that speak another control protocol: an OCP.1 device to
/// OCP.2 controllers, or an OCP.2 device to OCP.1 controllers. Each side speaks the protocol
/// that its endpoint or connection was made with.
///
/// The controllers connect to the endpoints of a host `OcaDevice`, which keeps the proxy. It
/// needs its default objects, as any device with endpoints does, but no controller sees them.
/// Make the proxy before the host has any controllers.
/// Each controller has a connection of its own to the proxied device, which so keeps its
/// locks apart from the others' and lets go of them when it leaves.
///
/// A controller loses its session when its connection to the device is lost, as it would
/// without a proxy: were that hidden, it would not know that its locks had gone. One that
/// uses datagrams has no connection that it could see end: its commands go unanswered until
/// it next sends a keepalive, and it is not told that its locks have gone.
///
/// The device sees the proxy and not the controllers, so whatever it lets the proxy do, it
/// lets every controller do: serve only those that may. The security manager is there only for
/// a controller that uses TLS, over a connection to the device that does too.
///
/// The proxy keeps each controller's subscriptions, so a controller can make any that a device
/// allows, by whichever of EV1 and EV2 it likes, whatever the proxied device supports: the proxy
/// subscribes there to whole events, by EV1 on OCP.1 and by EV2 on OCP.2. A controller gets the
/// device's notifications in the order that the device sent them, but one may come before the
/// response to a command that the device had answered first. One whose value the object's class
/// here does not have is not passed on.
public actor OcaProxy: OcaCommandForwarder, OcaEventSource {
  /// Makes a connection to the proxied device, without connecting it.
  public typealias ConnectionProvider =
    @OcaConnectionActor @Sendable () async throws -> OcaConnection

  private struct Entry {
    /// An ID can be used again once its controller has gone, so it is not enough to know one by.
    weak var controller: (any OcaController)?
    /// `nil` once the controller has expired: a command of its own can still come after that,
    /// and must not make another session, which nothing would end.
    let session: Session?
  }

  /// Of no device, as the objects that it is asked about are not the host's.
  private let subscriptionManager: SwiftOCADevice.OcaSubscriptionManager
  private let maximumControllers: Int
  private let logger: Logger
  private let connectionProvider: ConnectionProvider
  private var entries = [ObjectIdentifier: Entry]()

  /// Has `host` answer its controllers with what the proxied device answers. A connection to
  /// it is made for each, and no more than `maximumControllers`; a controller beyond them is
  /// disconnected.
  @discardableResult
  public init(
    host: OcaDevice,
    maximumControllers: Int = 32,
    logger: Logger = Logger(label: "com.padl.SwiftOCAProxy"),
    connectionProvider: @escaping ConnectionProvider
  ) async throws {
    subscriptionManager = try await OcaSubscriptionManager()
    self.maximumControllers = maximumControllers
    self.logger = logger
    self.connectionProvider = connectionProvider
    await subscriptionManager.set(eventSource: self)
    await host.set(commandForwarder: self)
  }

  deinit {
    for entry in entries.values {
      guard let session = entry.session else { continue }
      Task { [controller = entry.controller] in
        await session.close()
        await (controller as? any OcaControllerInternal)?.expire()
      }
    }
  }

  package func forward(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async throws -> Ocp1Response {
    guard let session = session(for: controller) else {
      await disconnect(controller, because: "it has expired, or there are too many")
      throw Ocp1Error.status(.deviceError)
    }
    if command.targetONo == OcaSubscriptionManagerONo, command.methodID.defLevel == 3,
       !Self.deviceWideMethodIDs.contains(command.methodID)
    {
      return try await subscriptionManager.handleCommand(command, from: controller)
    }
    return try await session.forward(command, from: controller)
  }

  /// The subscription manager's methods that are not about the controller's own subscriptions.
  private static let deviceWideMethodIDs = [
    SwiftOCA.OcaSubscriptionManager.Methods.disableNotifications.methodID,
    SwiftOCA.OcaSubscriptionManager.Methods.reEnableNotifications.methodID,
  ]

  package func subscribe(
    _ controller: any OcaController,
    to events: Set<OcaEvent>
  ) async -> [OcaEvent: OcaStatus] {
    await session(for: controller)?.subscribe(to: events) ?? [:]
  }

  package func unsubscribe(_ controller: any OcaController, from events: Set<OcaEvent>) async {
    await session(for: controller)?.unsubscribe(from: events)
  }

  package func didExpire(controller: any OcaController) async {
    let id = ObjectIdentifier(controller)
    let session = entries[id]?.session
    entries[id] = Entry(controller: controller, session: nil)
    await subscriptionManager.removeSubscriptions(of: controller)
    await session?.close()
  }

  /// The controller's session, which its first command makes; `nil` if it is to have none.
  private func session(for controller: any OcaController) -> Session? {
    let id = ObjectIdentifier(controller)
    if let entry = entries[id], entry.controller === controller { return entry.session }

    entries = entries.filter { $0.value.controller != nil }
    guard entries.values.count(where: { $0.session != nil }) < maximumControllers else {
      return nil
    }

    let session = Session(
      controller: controller,
      subscriptionManager: subscriptionManager,
      logger: logger,
      connectionProvider: connectionProvider
    )
    entries[id] = Entry(controller: controller, session: session)
    Task { [weak self] in
      let error = await session.waitUntilClosed()
      await self?.didClose(session, id: id, error: error)
    }
    return session
  }

  private func didClose(_ session: Session, id: ObjectIdentifier, error: (any Error)?) async {
    guard let entry = entries[id], entry.session === session else { return }
    entries[id] = Entry(controller: entry.controller, session: nil)
    await session.close()
    guard let controller = entry.controller else { return }
    await disconnect(
      controller,
      because: "no connection to the device\(error.map { ": \($0)" } ?? "")"
    )
  }

  private func disconnect(_ controller: any OcaController, because reason: String) async {
    logger.warning("disconnecting \(controller): \(reason)")
    await (controller as? any OcaControllerInternal)?.expire()
  }
}

/// A value that tasks can wait for before it is there, and go on with in the order that they
/// came: each wakes the next, as nothing is promised of the order in which tasks waiting for a
/// `Task`, or for an actor, go on.
@OcaConnectionActor
private final class Pending<Value: Sendable> {
  private var result: Result<Value, any Error>?
  private var waiters = [CheckedContinuation<(), Never>]()
  private var task: Task<(), Never>?

  init(_ operation: @escaping @OcaConnectionActor @Sendable () async throws -> Value) {
    task = Task { @OcaConnectionActor in
      do {
        result = try await .success(operation())
      } catch {
        result = .failure(error)
      }
      waiters.first?.resume()
    }
  }

  func cancel() { task?.cancel() }

  var value: Value {
    get async throws {
      if result == nil || !waiters.isEmpty {
        await withCheckedContinuation { waiters.append($0) }
        // the caller runs on this actor too, and so goes on before the one woken here
        waiters.removeFirst()
        waiters.first?.resume()
      }
      return try result!.get()
    }
  }
}

/// A controller's connection to the device, and what it knows of the device's objects.
@OcaConnectionActor
private final class Session {
  /// The device's refusals of a command that its object's class should have allowed.
  private static let mismatches: Set<OcaStatus> = [
    .badONo, .badMethod, .notImplemented, .badFormat, .parameterError,
  ]

  private static var translators = [ObjectIdentifier: MessageTranslator]()

  private weak let controller: (any OcaController)?
  private let subscriptionManager: SwiftOCADevice.OcaSubscriptionManager
  private let logger: Logger
  private let connectionProvider: OcaProxy.ConnectionProvider
  private let notifications: AsyncStream<Ocp1Notification2>.Continuation
  private lazy var connection = Pending { [connectionProvider, notifications] in
    try await Self.connect(connectionProvider, notifications)
  }
  private var translators = [OcaONo: Pending<MessageTranslator>]()
  /// Those that the controller has a subscription to at the device.
  private var subscribedEvents = Set<OcaEvent>()
  /// The last change to each event's subscription at the device, until it is done.
  private var subscriptionChanges = [OcaEvent: Task<OcaStatus, Never>]()

  nonisolated init(
    controller: any OcaController,
    subscriptionManager: SwiftOCADevice.OcaSubscriptionManager,
    logger: Logger,
    connectionProvider: @escaping OcaProxy.ConnectionProvider
  ) {
    self.controller = controller
    self.subscriptionManager = subscriptionManager
    self.logger = logger
    self.connectionProvider = connectionProvider
    let (stream, continuation) = AsyncStream.makeStream(of: Ocp1Notification2.self)
    notifications = continuation
    // one at a time, to keep their order, and apart from the connection's receiving, as it has
    // to go on for the class of an object to be known
    Task { [weak self] in
      for await notification in stream { await self?.deliver(notification) }
    }
  }

  private static func connect(
    _ connectionProvider: OcaProxy.ConnectionProvider,
    _ notifications: AsyncStream<Ocp1Notification2>.Continuation
  ) async throws -> OcaConnection {
    let connection = try await connectionProvider()
    // it is not to reconnect by itself, nor to read the device's tree for each controller
    try await connection.set(options: connection.options.copy(
      flags: connection.options.flags
        .intersection([.enableTracing, .disableCertificateVerification])
    ))
    connection.notificationHandler = { notifications.yield($0) }
    do {
      try Task.checkCancellation()
      try await connection.connect()
    } catch {
      try? await connection.disconnect()
      throw error
    }
    return connection
  }

  /// Returns when the connection has ended, with the error if it could not be made.
  func waitUntilClosed() async -> (any Error)? {
    do {
      for try await state in try await connection.value.connectionState where state != .connected {
        break
      }
      return nil
    } catch {
      return error
    }
  }

  func close() async {
    notifications.finish()
    connection.cancel()
    guard let connection = try? await connection.value else { return }
    if connection.isDatagram {
      // the device cannot see it end
      for event in subscribedEvents {
        guard (try? await connection.removeDeviceSubscription(to: event)) != nil else { break }
      }
    }
    try? await connection.disconnect()
  }

  func forward(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async throws -> Ocp1Response {
    let connection = try await connection.value
    if command.methodID.defLevel > 1 {
      try requireTransportSecurity(for: command.targetONo, controller, connection)
    }

    // every object has the root class's methods, whatever its own class
    let translator = if command.methodID.defLevel == 1 {
      Self.translator(for: SwiftOCA.OcaRoot.self)
    } else {
      try await translator(for: command.targetONo, connection)
    }
    // if it does not work out, the object may have been deleted, and its number given to one
    // of another class
    var isMismatched = true
    defer { if isMismatched { translators[command.targetONo] = nil } }
    let response = try await connection.sendCommandRrq(translator.translate(
      command,
      to: connection.controlProtocol.parameterFormat
    ))
    isMismatched = Self.mismatches.contains(response.statusCode)
    do {
      // its handle is the connection's: the controller's own replaces it when it is sent
      return try translator.translate(
        response,
        answering: command,
        to: controller.controlProtocol.parameterFormat
      )
    } catch {
      isMismatched = true
      // not the parameters of either, which may hold a key
      logger.warning(
        "cannot translate the response to \(command.methodID) on \(command.targetONo): \(error)"
      )
      throw Ocp1Error.status(.processingFailed)
    }
  }

  /// Neither side sees whether the other's connection has TLS, so only the proxy can keep the
  /// security manager from a controller without it.
  private func requireTransportSecurity(
    for objectNumber: OcaONo,
    _ controller: any OcaController,
    _ connection: OcaConnection
  ) throws {
    guard objectNumber != OcaSecurityManagerONo ||
      controller.flags.contains(.hasTransportLayerSecurity) && connection.hasTransportLayerSecurity
    else { throw Ocp1Error.status(.notImplemented) }
  }

  func subscribe(to events: Set<OcaEvent>) async -> [OcaEvent: OcaStatus] {
    await changeSubscriptions(to: events) { [self] event in
      do {
        guard let controller else { return .deviceError }
        let connection = try await connection.value
        try requireTransportSecurity(for: event.emitterONo, controller, connection)
        // asked for now, so that the first notification need not wait: the object may be a new
        // one, with the number of one that has been removed
        translators[event.emitterONo] = nil
        _ = pendingTranslator(for: event.emitterONo, connection)
        try await connection.addDeviceSubscription(to: event)
        subscribedEvents.insert(event)
        return .ok
      } catch let Ocp1Error.status(status) {
        // not every device refuses one that it has already with the same status
        let isRefusal = status == .invalidRequest || subscribedEvents.contains(event)
        guard isRefusal, status != .badONo else {
          subscribedEvents.remove(event)
          return status
        }
        subscribedEvents.insert(event)
        return .invalidRequest
      } catch Ocp1Error.responseTimeout {
        return .timeout
      } catch {
        return .deviceError
      }
    }
  }

  func unsubscribe(from events: Set<OcaEvent>) async {
    _ = await changeSubscriptions(to: events) { [self] event in
      // it may have another, or have made one since
      guard let controller,
            await subscriptionManager.subscriptions(of: controller, to: event).isEmpty
      else { return .ok }
      subscribedEvents.remove(event)
      try? await connection.value.removeDeviceSubscription(to: event)
      return .ok
    }
  }

  /// Does `change` for each event, for no more at once than a device takes commands, and for any
  /// one event only when the changes to it before have been done.
  private func changeSubscriptions(
    to events: Set<OcaEvent>,
    _ change: @escaping @OcaConnectionActor @Sendable (OcaEvent) async -> OcaStatus
  ) async -> [OcaEvent: OcaStatus] {
    var changes = [(event: OcaEvent, task: Task<OcaStatus, Never>)]()
    for (index, event) in events.enumerated() {
      let previous = subscriptionChanges[event]
      let earlier = index < OcaMaximumConcurrentPdus
        ? nil : changes[index - OcaMaximumConcurrentPdus].task
      let task = Task { @OcaConnectionActor in
        _ = await previous?.value
        _ = await earlier?.value
        return await change(event)
      }
      subscriptionChanges[event] = task
      changes.append((event, task))
    }
    var statuses = [OcaEvent: OcaStatus]()
    for (event, task) in changes {
      statuses[event] = await task.value
      if subscriptionChanges[event] == task { subscriptionChanges[event] = nil }
    }
    return statuses
  }

  /// Passes a notification from the device on to the controller, by its subscriptions.
  private func deliver(_ notification: Ocp1Notification2) async {
    let event = notification.event
    guard let controller else { return }
    let subscriptions = await subscriptionManager.subscriptions(of: controller, to: event)
    guard !subscriptions.isEmpty else { return }

    do {
      if notification.notificationType == .exception {
        // EV1 has none
        guard subscriptions.contains(where: { $0.version == .ev2 }) else { return }
        try await controller.queueOrSendMessages([notification], type: .ocaNtf2)
        return
      }

      let eventData = notification.eventData
      let translator = try await translator(for: event.emitterONo, connection.value)
      let propertyID = event.eventID == OcaPropertyChangedEventID
        ? try OcaEventDataCoding.propertyID(from: eventData) : nil
      if propertyID == OcaPropertyID("3.2"), translator.type is SwiftOCA.OcaBlock.Type {
        // the block's objects have changed, and the numbers of old ones may be used again
        translators.removeAll()
      }
      try await controller.notify(
        event,
        parameters: OcaEventParameters({
          try translator.translate(eventData, event: event, to: $0)
        }, propertyID: propertyID),
        subscriptions: subscriptions
      )
    } catch Ocp1Error.notConnected {
      // the controller or the device is on its way out
    } catch Ocp1Error.unhandledEvent {
      // of a class newer than the one here, so there may be many
      logger.debug("not passing on \(event), which its object's class here does not have")
    } catch {
      logger.warning("cannot pass on \(event): \(error)")
    }
  }

  /// The translator for the class of an object, which the device is asked for once, or for
  /// the nearest ancestor of it that is registered.
  private func translator(
    for objectNumber: OcaONo,
    _ connection: OcaConnection
  ) async throws -> MessageTranslator {
    do {
      return try await pendingTranslator(for: objectNumber, connection).value
    } catch {
      translators[objectNumber] = nil
      throw error
    }
  }

  private func pendingTranslator(
    for objectNumber: OcaONo,
    _ connection: OcaConnection
  ) -> Pending<MessageTranslator> {
    if let translator = translators[objectNumber] { return translator }
    let translator = Pending {
      try await Self.translator(for: OcaClassRegistry.shared.type(
        for: connection.getClassIdentification(objectNumber: objectNumber)
      ))
    }
    translators[objectNumber] = translator
    return translator
  }

  private static func translator(for type: SwiftOCA.OcaRoot.Type) -> MessageTranslator {
    if let translator = translators[ObjectIdentifier(type)] { return translator }
    let translator = MessageTranslator(type)
    translators[ObjectIdentifier(type)] = translator
    return translator
  }
}
#endif
