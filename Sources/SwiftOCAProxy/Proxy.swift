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
/// The controllers connect to the endpoints of `device`, whose own objects none of them sees.
/// Each has a connection of its own to the proxied device, which so keeps its locks apart
/// from the others' and lets go of them when it leaves. A controller loses its session when
/// its connection to the device is lost, as it would without a proxy: were that hidden, it
/// would not know that its locks had gone.
///
/// Subscriptions are not supported yet, and are answered with NotImplemented.
public final class OcaProxy: Sendable {
  /// Makes a connection to the proxied device, without connecting it. The options are those
  /// that a proxy of an OCP.1 device needs; with others, the connection must still not
  /// reconnect of its own accord.
  public typealias ConnectionProvider =
    @OcaConnectionActor @Sendable (OcaConnectionOptions) async throws -> OcaConnection

  /// The device whose endpoints face the controllers.
  public let device: OcaDevice

  /// `maximumControllers` bounds the connections made to the proxied device; a controller
  /// beyond them is disconnected.
  public init(
    device: OcaDevice,
    maximumControllers: Int = 32,
    logger: Logger = Logger(label: "com.padl.SwiftOCAProxy"),
    connectionProvider: @escaping ConnectionProvider
  ) async {
    self.device = device
    await device.set(commandForwarder: Forwarder(
      maximumControllers: maximumControllers,
      logger: logger,
      connectionProvider: connectionProvider
    ))
  }
}

/// The sessions of a proxy's controllers. The device keeps it for as long as it may be sent
/// a command.
private actor Forwarder: OcaCommandForwarder {
  private struct Entry {
    /// An ID can be used again once its controller has gone, so it is not enough to know one by.
    weak var controller: (any OcaController)?
    let session: Session
  }

  private let maximumControllers: Int
  private let logger: Logger
  private let connectionProvider: OcaProxy.ConnectionProvider
  private var entries = [ObjectIdentifier: Entry]()

  init(
    maximumControllers: Int,
    logger: Logger,
    connectionProvider: @escaping OcaProxy.ConnectionProvider
  ) {
    self.maximumControllers = maximumControllers
    self.logger = logger
    self.connectionProvider = connectionProvider
  }

  func forward(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async -> Ocp1Response {
    let status: OcaStatus
    do {
      guard let session = session(for: controller) else {
        logger.warning("refusing \(controller): there are already \(entries.count) controllers")
        await Self.disconnect(controller)
        throw Ocp1Error.status(.deviceError)
      }
      return try await session.forward(command, to: controller.controlProtocol.parameterFormat)
    } catch let Ocp1Error.status(error) {
      status = error
    } catch Ocp1Error.responseTimeout {
      status = .timeout
    } catch {
      logger.warning("failed to forward \(command) from \(controller): \(error)")
      status = .deviceError
    }
    return Ocp1Response(handle: command.handle, statusCode: status)
  }

  func didExpire(controller: any OcaController) async {
    await entries.removeValue(forKey: ObjectIdentifier(controller))?.session.close()
  }

  /// The controller's session, which its first command makes; `nil` if there are too many.
  private func session(for controller: any OcaController) -> Session? {
    if let entry = entries[ObjectIdentifier(controller)], entry.controller === controller {
      return entry.session
    }

    // a command can be handled after its controller has expired, and make a session that
    // nothing ends
    for (id, entry) in entries where entry.controller == nil {
      entries[id] = nil
      Task { await entry.session.close() }
    }
    guard entries.count < maximumControllers else { return nil }

    let session = Session(logger: logger, connectionProvider: connectionProvider) { [weak self] in
      await self?.didLoseConnection($0, error: $1)
    }
    entries[ObjectIdentifier(controller)] = Entry(controller: controller, session: session)
    return session
  }

  private func didLoseConnection(_ session: Session, error: (any Error)?) async {
    guard let (id, entry) = entries.first(where: { $0.value.session === session }) else { return }
    entries[id] = nil
    await session.close()
    guard let controller = entry.controller else { return }
    logger.warning(
      "disconnecting \(controller): no connection to the device\(error.map { ": \($0)" } ?? "")"
    )
    await Self.disconnect(controller)
  }

  /// Does nothing for a datagram controller, which has no connection to close: its next
  /// command makes another session.
  private static func disconnect(_ controller: any OcaController) async {
    try? await (controller as? any OcaControllerInternal)?.close()
  }
}

/// A controller's connection to the device, and what it knows of the device's objects.
@OcaConnectionActor
private final class Session {
  /// The lock manager's method that the device may answer only after the time it is given.
  private static let lockWaitMethodID = SwiftOCA.OcaLockManager.Methods.lockWait.methodID

  /// The methods that need the device's events to be passed on. EV1's have no place in OCP.2.
  private static let subscriptionMethodIDs = Set<OcaMethodID>(
    ([1, 2, 5, 6] + (8...15)).map { OcaMethodID(defLevel: 3, methodIndex: $0) }
  )

  private static var translators = [ObjectIdentifier: MessageTranslator]()

  private let logger: Logger
  private let connection: Task<OcaConnection, any Error>
  private var monitor: Task<(), Never>?
  private var translators = [OcaONo: MessageTranslator]()

  /// `onConnectionLost` is told if the connection cannot be made, or ends before `close`.
  nonisolated init(
    logger: Logger,
    connectionProvider: @escaping OcaProxy.ConnectionProvider,
    onConnectionLost: @escaping @Sendable (Session, (any Error)?) async -> ()
  ) {
    self.logger = logger
    connection = Task { @OcaConnectionActor in
      let connection = try await connectionProvider(OcaConnectionOptions(flags: []))
      do {
        try await connection.connect()
      } catch {
        try? await connection.disconnect()
        throw error
      }
      return connection
    }
    Task { @OcaConnectionActor in monitorConnection(onConnectionLost) }
  }

  private func monitorConnection(
    _ onConnectionLost: @escaping @Sendable (Session, (any Error)?) async -> ()
  ) {
    monitor = Task { [weak self, connection] in
      var failure: (any Error)?
      do {
        for try await state in try await connection.value.connectionState where state != .connected {
          break
        }
      } catch {
        failure = error
      }
      guard !Task.isCancelled, let self else { return }
      await onConnectionLost(self, failure)
    }
  }

  func close() async {
    monitor?.cancel()
    connection.cancel()
    try? await connection.value.disconnect()
  }

  func forward(
    _ command: Ocp1Command,
    to format: OcaParameterFormat
  ) async throws -> Ocp1Response {
    if command.targetONo == OcaSubscriptionManagerONo,
       Self.subscriptionMethodIDs.contains(command.methodID)
    {
      throw Ocp1Error.status(.notImplemented)
    }

    let connection = try await connection.value
    let translator = try await translator(for: command.targetONo, connection)
    let request = try translator.translate(
      command,
      to: connection.controlProtocol.parameterFormat
    )
    let response = try await connection.sendCommandRrq(request, allowing: Self.extraTime(command))
    if response.statusCode == .badONo {
      // it has been deleted, and another object may be given its number
      translators[command.targetONo] = nil
    }
    do {
      // its handle is the connection's: the controller's own replaces it when it is sent
      return try translator.translate(response, answering: command, to: format)
    } catch {
      logger.warning("cannot translate the response to \(command): \(error)")
      throw Ocp1Error.status(.processingFailed)
    }
  }

  /// How much longer than any other command the device may take over this one.
  private static func extraTime(_ command: Ocp1Command) -> Duration {
    guard command.targetONo == OcaLockManagerONo, command.methodID == lockWaitMethodID,
          let parameters = try? command.parameters.decode(
            SwiftOCA.OcaLockManager.LockWaitParameters.self
          ),
          parameters.timeout > 0
    else { return .zero }
    // `Duration` traps on a longer one than it can hold
    return .seconds(Double(min(parameters.timeout, 1e9)))
  }

  /// The translator for the object's class, or for the nearest ancestor of it that is
  /// registered, which the device is asked for once.
  private func translator(
    for objectNumber: OcaONo,
    _ connection: OcaConnection
  ) async throws -> MessageTranslator {
    if let translator = translators[objectNumber] { return translator }

    let type = try await OcaClassRegistry.shared.type(
      for: connection.getClassIdentification(objectNumber: objectNumber)
    )
    let translator = Self.translators[ObjectIdentifier(type)] ?? MessageTranslator(type)
    Self.translators[ObjectIdentifier(type)] = translator
    translators[objectNumber] = translator
    return translator
  }
}
#endif
