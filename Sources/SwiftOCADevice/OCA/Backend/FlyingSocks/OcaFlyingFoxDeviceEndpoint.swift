//
// Copyright (c) 2024-2026 PADL Software Pty Ltd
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

#if canImport(FlyingFox)

import AsyncAlgorithms
import AsyncExtensions
import FlyingFox
import FlyingSocks
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Logging
import SwiftOCA
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#elseif canImport(WinSDK)
import WinSDK
#endif

/// FlyingFox's log, in the endpoint's. Its server logs the `CancellationError` that a
/// cancelled run ends with as critical; from a cancelled task, that is the endpoint
/// stopping as asked, so it is logged at debug.
private struct OcaFlyingFoxLogger: FlyingSocks.Logging {
  let logger: Logger

  func logDebug(_ debug: @autoclosure () -> String) {
    logger.debug("\(debug())")
  }

  func logInfo(_ info: @autoclosure () -> String) {
    logger.info("\(info())")
  }

  func logWarning(_ warning: @autoclosure () -> String) {
    logger.warning("\(warning())")
  }

  func logError(_ error: @autoclosure () -> String) {
    if Task.isCancelled {
      logger.debug("\(error())")
    } else {
      logger.error("\(error())")
    }
  }

  func logCritical(_ critical: @autoclosure () -> String) {
    if Task.isCancelled {
      logger.debug("\(critical())")
    } else {
      logger.critical("\(critical())")
    }
  }
}

@available(*, deprecated, renamed: "OcaFlyingFoxDeviceEndpoint")
public typealias Ocp1FlyingFoxDeviceEndpoint = OcaFlyingFoxDeviceEndpoint

@OcaDevice
public final class OcaFlyingFoxDeviceEndpoint: OcaDeviceEndpointPrivate,
  OcaBonjourRegistrableDeviceEndpoint,
  CustomStringConvertible
{
  package typealias ControllerType = OcaFlyingFoxController

  public var controllers: [OcaController] {
    _controllers
  }

  package let timeout: Duration
  package let device: OcaDevice
  package let logger: Logger
  /// The HTTP path each control protocol is served on, advertised as its service's `path`
  /// TXT record when it is not `/` (AES70-4 Table 5). Protocols sharing a path are told
  /// apart by the WebSocket subprotocol the client offers.
  public nonisolated let paths: [OcaControlProtocol: String]
  package nonisolated(unsafe) var enableMessageTracing = false

  private(set) var httpServer: HTTPServer!
  nonisolated let storage: sockaddr_storage
  /// The network interface the listening socket is bound to (`SO_BINDTODEVICE`,
  /// `IP_BOUND_IF`), so that it serves only what arrives on that interface, on whichever
  /// addresses it has; nil for any.
  public nonisolated let interfaceName: String?
  private var _controllers = [OcaFlyingFoxController]()
  #if canImport(dnssd)
  private var _endpointRegistrarTask: Task<(), Error>?
  #endif

  final class Handler: WSMessageHandler, @unchecked
  Sendable {
    package weak var endpoint: OcaFlyingFoxDeviceEndpoint?
    /// the peer the WebSocket upgrade came from, for logging
    private let identifier: String
    package let controlProtocol: OcaControlProtocol

    init(
      _ endpoint: OcaFlyingFoxDeviceEndpoint?,
      controlProtocol: OcaControlProtocol,
      peer: HTTPRequest.Address?
    ) {
      self.endpoint = endpoint
      self.controlProtocol = controlProtocol
      identifier = switch peer {
      case let .ip4(address, port), let .ip6(address, port):
        "\(address):\(port)"
      case let .unix(path) where !path.isEmpty:
        path
      default:
        "unknown"
      }
    }

    func makeMessages(for client: AsyncStream<WSMessage>) async throws
      -> AsyncStream<WSMessage>
    {
      let output = AsyncChannel<WSMessage>()
      let controller = OcaFlyingFoxController(
        endpoint: endpoint,
        controlProtocol: controlProtocol,
        identifier: identifier,
        inputStream: client,
        output: output
      )
      let task = Task { @OcaDevice in
        if let endpoint {
          await controller.handle(for: endpoint)
        }
      }
      let outlet = Outlet(output, task: task)
      return AsyncStream { await outlet.next() }
    }
  }

  /// The controller's messages, as the server pulls them. The server lets go of the stream
  /// once the connection has ended, however it ended. That frees any waiting sender, and
  /// then lets the controller go.
  private final class Outlet: Sendable {
    private let output: AsyncChannel<WSMessage>
    private let task: Task<(), Never>

    init(_ output: AsyncChannel<WSMessage>, task: Task<(), Never>) {
      self.output = output
      self.task = task
    }

    func next() async -> WSMessage? {
      var messages = output.makeAsyncIterator()
      return await messages.next()
    }

    deinit {
      output.finish()
      task.cancel()
    }
  }

  /// Serves each of `controlProtocols` at its path in `paths`, or at `/`. Protocols
  /// sharing a path are told apart by the subprotocol the client offers: `AES70-OCP.1`
  /// for OCP.1, `AES70-OCP.2` for OCP.2. A client offering neither gets OCP.1.
  /// `interfaceName` binds an IPv4 or IPv6 listener to that network interface, on Linux
  /// and Darwin; running the endpoint fails if there is no such interface.
  public convenience init(
    address: Data,
    interfaceName: String? = nil,
    timeout: Duration = OcaDevice.DefaultTimeout,
    device: OcaDevice = OcaDevice.shared,
    controlProtocols: Set<OcaControlProtocol> = [.ocp1],
    paths: [OcaControlProtocol: String] = [:],
    logger: Logger = Logger(label: "com.padl.SwiftOCADevice.OcaFlyingFoxDeviceEndpoint")
  ) async throws {
    var storage = sockaddr_storage()
    _ = withUnsafeMutableBytes(of: &storage) { dst in
      address.withUnsafeBytes { src in
        memcpy(dst.baseAddress!, src.baseAddress!, src.count)
      }
    }
    try await self.init(
      address: storage,
      interfaceName: interfaceName,
      timeout: timeout,
      device: device,
      controlProtocols: controlProtocols,
      paths: paths,
      logger: logger
    )
  }

  private init(
    address: sockaddr_storage,
    interfaceName: String?,
    timeout: Duration = OcaDevice.DefaultTimeout,
    device: OcaDevice = OcaDevice.shared,
    controlProtocols: Set<OcaControlProtocol> = [.ocp1],
    paths: [OcaControlProtocol: String] = [:],
    logger: Logger = Logger(label: "com.padl.SwiftOCADevice.OcaFlyingFoxDeviceEndpoint")
  ) async throws {
    guard !controlProtocols.isEmpty else { throw Ocp1Error.unsupportedControlProtocol }
    self.device = device
    storage = address
    self.interfaceName = interfaceName
    self.timeout = timeout
    self.paths = Dictionary(uniqueKeysWithValues: controlProtocols.map { controlProtocol in
      let path = paths[controlProtocol] ?? "/"
      return (controlProtocol, path.hasPrefix("/") ? path : "/" + path)
    })
    self.logger = logger

    // FIXME: API impedance mismatch
    let address: FlyingSocks.SocketAddress

    switch storage.ss_family {
    case sa_family_t(AF_INET):
      address = try sockaddr_in.make(from: storage)
    case sa_family_t(AF_INET6):
      address = try sockaddr_in6.make(from: storage)
    case sa_family_t(AF_LOCAL):
      address = try sockaddr_un.make(from: storage)
    default:
      throw Ocp1Error.unknownServiceType
    }

    var configuration = HTTPServer.Configuration(
      address: address,
      timeout: timeout.timeInterval,
      logger: OcaFlyingFoxLogger(logger: logger)
    )
    configuration.webSocketMaxFrameSize = maximumPduSize
    configuration.configureListeningSocket = { [family = storage.ss_family] socket in
      // IPv6 only, as the other endpoints are, so that an IPv4 endpoint can share the port
      if family == sa_family_t(AF_INET6) {
        let ipv6Only = BoolSocketOption(level: CInt(IPPROTO_IPV6), name: IPV6_V6ONLY)
        try socket.setValue(true, for: ipv6Only)
      }
      if let interfaceName, family != sa_family_t(AF_LOCAL) {
        try socket.bind(toInterface: interfaceName, family: family)
      }
    }
    httpServer = HTTPServer(config: configuration)

    // one route per path; the protocols sharing it are told apart by the subprotocol.
    // Routes match upgrades only, so any other request to the path falls through to a
    // route added with `appendRoute`.
    let routes = Dictionary(grouping: self.paths, by: \.value).mapValues { $0.map(\.key) }
    for (path, sharing) in routes {
      let route = HTTPRoute("GET \(path)", headers: [Self.upgradeHeader: "websocket"])
      await httpServer.appendRoute(route) { [weak self] request in
        // FlyingFox keeps only the last of a repeated header, so a subprotocol
        // offered on a second Sec-WebSocket-Protocol line is not seen
        let offered = request.headers[Self.webSocketProtocolHeader]?
          .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
        guard let controlProtocol = Self.controlProtocol(offering: offered, among: sharing)
        else {
          return HTTPResponse(statusCode: .badRequest)
        }
        // one handler per upgrade, so the controller knows its peer
        var response = try await WebSocketHTTPHandler
          .webSocket(
            Handler(self, controlProtocol: controlProtocol, peer: request.remoteAddress),
            capacity: Self.webSocketCapacity
          )
          .handleRequest(request)
        // RFC 6455 4.2.2: echo the subprotocol we speak if the client offered it
        if let subprotocol = controlProtocol.webSocketSubprotocol,
           response.statusCode == .switchingProtocols, offered.contains(subprotocol)
        {
          response.headers[Self.webSocketProtocolHeader] = subprotocol
        }
        return response
      }
    }

    try await device.add(endpoint: self)
  }

  /// How many of a peer's messages may wait for its controller, and frames for the peer. A
  /// message can be as large as a PDU, so the rest wait in the peer's socket.
  private nonisolated static let webSocketCapacity = 1

  nonisolated static let webSocketProtocolHeader = HTTPHeader("Sec-WebSocket-Protocol")
  nonisolated static let upgradeHeader = HTTPHeader("Upgrade")

  /// Serves `route` alongside the control protocols, for example static files for a web
  /// user interface. The control protocols' routes, which match WebSocket upgrades only,
  /// take precedence, so `route` may share their paths (e.g. `GET /*`).
  public func appendRoute(_ route: HTTPRoute, to handler: some HTTPHandler) async {
    await httpServer.appendRoute(route, to: handler)
  }

  /// Serves `route` alongside the control protocols with a closure; see
  /// `appendRoute(_:to:)`.
  public func appendRoute(
    _ route: HTTPRoute,
    handler: @Sendable @escaping (HTTPRequest) async throws -> HTTPResponse
  ) async {
    await httpServer.appendRoute(route, handler: handler)
  }

  /// The port the endpoint listens on: the one it was given, or for port 0 the one the
  /// system chose, once it is listening; nil until then.
  public var listeningPort: UInt16? {
    get async {
      if port != 0 { return port }
      switch await httpServer.listeningAddress {
      case let .ip4(_, port), let .ip6(_, port): return port
      default: return nil
      }
    }
  }

  /// Waits until the endpoint is listening, or throws after `timeout`.
  public func waitUntilListening(timeout: Duration = .seconds(5)) async throws {
    try await httpServer.waitUntilListening(timeout: timeout.timeInterval)
  }

  public nonisolated var description: String {
    let address = interfaceName.map { "\(storage._presentationAddress) on \($0)" } ??
      storage._presentationAddress
    return "\(type(of: self))(address: \(address), timeout: \(timeout))"
  }

  public func run() async throws {
    // HTTPServer binds when it runs, so a socket file left behind by an earlier endpoint
    // must be removed first, but not while this endpoint's server is already running
    let socketPath = await httpServer.isListening ? nil : socketPath
    if let socketPath { try unlinkSocketFile(at: socketPath) }
    defer { if let socketPath { try? unlinkSocketFile(at: socketPath) } }
    do {
      if port != 0 {
        #if canImport(dnssd)
        _endpointRegistrarTask = makeBonjourRegistrarTask(for: device)
        #endif
      }
      try await httpServer.run()
    } catch {
      throw error
    }
  }

  /// The protocols served, in `OcaControlProtocol` order.
  public nonisolated var controlProtocols: [OcaControlProtocol] {
    OcaControlProtocol.allCases.filter { paths[$0] != nil }
  }

  /// The protocol a WebSocket upgrade on a shared path speaks: the first the client
  /// offered, in its order of preference, else OCP.1, else the first served. AES70-3
  /// 8.4.3.4.2 has a controller offer `AES70-OCP.1`, but controllers that predate it
  /// offer no subprotocol. `nil` if the client named only control protocols that the
  /// path does not serve: upgrading would have it speak one the device does not expect.
  nonisolated static func controlProtocol(
    offering offered: [String],
    among sharing: [OcaControlProtocol]
  ) -> OcaControlProtocol? {
    let sharing = OcaControlProtocol.allCases.filter(sharing.contains)
    if let controlProtocol = offered.lazy.compactMap({ subprotocol in
      sharing.first { $0.webSocketSubprotocol == subprotocol }
    }).first {
      return controlProtocol
    }
    let known = OcaControlProtocol.allCases.compactMap(\.webSocketSubprotocol)
    guard !offered.contains(where: known.contains) else { return nil }
    return sharing.contains(.ocp1) ? .ocp1 : sharing[0]
  }

  /// The first protocol's service; `advertisedServices` has one per protocol.
  public nonisolated var serviceType: OcaNetworkAdvertisingServiceType {
    advertisedServices[0].serviceType
  }

  public nonisolated var txtRecordAdditions: [(String, String)] {
    advertisedServices[0].txtRecordAdditions
  }

  public nonisolated var advertisedServices: [(
    serviceType: OcaNetworkAdvertisingServiceType,
    txtRecordAdditions: [(String, String)]
  )] {
    controlProtocols.map { controlProtocol in
      let path = paths[controlProtocol]!
      return (
        OcaNetworkAdvertisingServiceType.tcpWebSocket.withControlProtocol(controlProtocol),
        path == "/" ? [] : [("path", path)]
      )
    }
  }

  public nonisolated var port: UInt16 {
    (try? storage.port) ?? 0
  }

  private nonisolated var socketPath: String? {
    storage.ss_family == sa_family_t(AF_LOCAL) ? storage._presentationAddress : nil
  }

  package func add(controller: OcaFlyingFoxController) async {
    _controllers.append(controller)
  }

  package func remove(controller: OcaFlyingFoxController) async {
    _controllers.removeAll(where: { $0.id == controller.id })
  }
}
#endif
