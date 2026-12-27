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
/// Subscriptions are not supported yet, and are answered with NotImplemented.
public actor OcaProxy: OcaCommandForwarder {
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
  ) async {
    self.maximumControllers = maximumControllers
    self.logger = logger
    self.connectionProvider = connectionProvider
    await host.set(commandForwarder: self)
  }

  deinit {
    for session in entries.values.compactMap(\.session) {
      Task { await session.close() }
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
    return try await session.forward(command, from: controller)
  }

  package func didExpire(controller: any OcaController) async {
    let id = ObjectIdentifier(controller)
    let session = entries[id]?.session
    entries[id] = Entry(controller: controller, session: nil)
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

    let session = Session(logger: logger, connectionProvider: connectionProvider)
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
  /// The methods that need the device's events to be passed on. EV1's have no place in OCP.2.
  private static let subscriptionMethodIDs: Set<OcaMethodID> = {
    typealias Methods = SwiftOCA.OcaSubscriptionManager.Methods
    return [
      Methods.addSubscription.methodID,
      Methods.removeSubscription.methodID,
      Methods.addPropertyChangeSubscription.methodID,
      Methods.removePropertyChangeSubscription.methodID,
      Methods.addSubscription2.methodID,
      Methods.removeSubscription2.methodID,
      Methods.addPropertyChangeSubscription2.methodID,
      Methods.removePropertyChangeSubscription2.methodID,
      Methods.addSubscription2List.methodID,
      Methods.removeSubscription2List.methodID,
      Methods.addPropertyChangeSubscription2List.methodID,
      Methods.removePropertyChangeSubscription2List.methodID,
    ]
  }()

  /// The device's refusals of a command that its object's class should have allowed.
  private static let mismatches: Set<OcaStatus> = [
    .badONo, .badMethod, .notImplemented, .badFormat, .parameterError,
  ]

  private static var translators = [ObjectIdentifier: MessageTranslator]()

  private let logger: Logger
  private let connectionProvider: OcaProxy.ConnectionProvider
  private lazy var connection = Pending { [connectionProvider] in
    try await Self.connect(connectionProvider)
  }
  private var translators = [OcaONo: Pending<MessageTranslator>]()

  nonisolated init(logger: Logger, connectionProvider: @escaping OcaProxy.ConnectionProvider) {
    self.logger = logger
    self.connectionProvider = connectionProvider
  }

  private static func connect(
    _ connectionProvider: OcaProxy.ConnectionProvider
  ) async throws -> OcaConnection {
    let connection = try await connectionProvider()
    // it is not to reconnect by itself, nor to read the device's tree for each controller
    try await connection.set(options: connection.options.copy(
      flags: connection.options.flags
        .intersection([.enableTracing, .disableCertificateVerification])
    ))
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
    connection.cancel()
    try? await connection.value.disconnect()
  }

  func forward(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async throws -> Ocp1Response {
    if command.targetONo == OcaSubscriptionManagerONo,
       Self.subscriptionMethodIDs.contains(command.methodID)
    {
      throw Ocp1Error.status(.notImplemented)
    }

    let connection = try await connection.value
    // the device cannot see that the controller has no TLS, nor the controller that the
    // connection to the device has none
    if command.targetONo == OcaSecurityManagerONo, command.methodID.defLevel > 1,
       !controller.flags.contains(.hasTransportLayerSecurity) ||
       !connection.hasTransportLayerSecurity
    {
      throw Ocp1Error.status(.notImplemented)
    }

    let translator = try await translator(for: command, connection)
    let response = try await connection.sendCommandRrq(translator.translate(
      command,
      to: connection.controlProtocol.parameterFormat
    ))
    if Self.mismatches.contains(response.statusCode) {
      // the object may have been deleted, and its number given to one of another class
      translators[command.targetONo] = nil
    }
    do {
      // its handle is the connection's: the controller's own replaces it when it is sent
      return try translator.translate(
        response,
        answering: command,
        to: controller.controlProtocol.parameterFormat
      )
    } catch {
      translators[command.targetONo] = nil
      // not the parameters of either, which may hold a key
      logger.warning(
        "cannot translate the response to \(command.methodID) on \(command.targetONo): \(error)"
      )
      throw Ocp1Error.status(.processingFailed)
    }
  }

  /// The translator for the class of the command's object, which the device is asked for
  /// once, or for the nearest ancestor of it that is registered.
  private func translator(
    for command: Ocp1Command,
    _ connection: OcaConnection
  ) async throws -> MessageTranslator {
    // every object has the root class's methods, whatever its own class
    if command.methodID.defLevel == 1 { return Self.translator(for: SwiftOCA.OcaRoot.self) }

    let objectNumber = command.targetONo
    let translator = translators[objectNumber] ?? Pending {
      try await Self.translator(for: OcaClassRegistry.shared.type(
        for: connection.getClassIdentification(objectNumber: objectNumber)
      ))
    }
    translators[objectNumber] = translator
    do {
      return try await translator.value
    } catch {
      translators[objectNumber] = nil
      throw error
    }
  }

  private static func translator(for type: SwiftOCA.OcaRoot.Type) -> MessageTranslator {
    if let translator = translators[ObjectIdentifier(type)] { return translator }
    let translator = MessageTranslator(type)
    translators[ObjectIdentifier(type)] = translator
    return translator
  }
}
#endif
