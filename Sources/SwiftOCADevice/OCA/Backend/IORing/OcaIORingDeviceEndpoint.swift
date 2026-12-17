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

#if canImport(IORing) && NonEmbeddedBuild

import AsyncAlgorithms
@preconcurrency
import AsyncExtensions
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Glibc

#if swift(>=6.0)
public import IORing
package import IORingUtils
#else
public import IORing
@_implementationOnly import IORingUtils
#endif

import Logging
import SocketAddress
@_spi(SwiftOCAPrivate)
import SwiftOCA
import struct SystemPackage.Errno

@available(*, deprecated, renamed: "OcaIORingDeviceEndpoint")
public typealias Ocp1IORingDeviceEndpoint = OcaIORingDeviceEndpoint

@OcaDevice
open class OcaIORingDeviceEndpoint: OcaBonjourRegistrableDeviceEndpoint,
  CustomStringConvertible
{
  public nonisolated let address: any SocketAddress
  /// The network interface the socket is bound to (`SO_BINDTODEVICE`), so that it serves
  /// only what arrives on that interface, on whichever addresses it has; nil for any.
  public nonisolated let interfaceName: String?
  package nonisolated let timeout: Duration
  package nonisolated let device: OcaDevice
  package nonisolated let logger: Logger
  package nonisolated let ring: IORing
  package nonisolated let controlProtocol: OcaControlProtocol
  package nonisolated(unsafe) var enableMessageTracing = false

  package var socket: Socket?
  #if canImport(dnssd)
  private var _endpointRegistrarTask: Task<(), Error>?
  #endif

  open var controllers: [OcaController] {
    []
  }

  /// `interfaceName` binds an IPv4 or IPv6 endpoint's socket to that network interface;
  /// running the endpoint fails if there is no such interface.
  public init(
    address: any SocketAddress,
    interfaceName: String? = nil,
    timeout: Duration = OcaDevice.DefaultTimeout,
    device: OcaDevice = OcaDevice.shared,
    controlProtocol: OcaControlProtocol = .ocp1,
    logger: Logger = Logger(label: "com.padl.SwiftOCADevice.OcaIORingDeviceEndpoint"),
    ring: IORing = .shared
  ) async throws {
    self.address = address
    self.interfaceName = interfaceName
    self.timeout = timeout
    self.device = device
    self.controlProtocol = controlProtocol
    self.logger = logger
    self.ring = ring
    try await device.add(endpoint: self)
  }

  open nonisolated var description: String {
    "\(type(of: self))(address: \(listeningDescription), timeout: \(timeout))"
  }

  /// The address, and the interface the socket is bound to if any, as logged.
  package nonisolated var listeningDescription: String {
    let address = address._presentationAddress
    guard let interfaceName else { return address }
    return "\(address) on \(interfaceName)"
  }

  /// Binds `socket` to `interfaceName`, if there is one, for an IPv4 or IPv6 endpoint.
  package nonisolated func bindToInterface(_ socket: Socket) throws {
    try Self.bind(socket, toInterface: interfaceName, family: address.family)
  }

  /// Binds `socket` of `family` to `interfaceName`, if there is one and `family` is IPv4 or
  /// IPv6, for an endpoint that binds its socket before it is initialized. Throws `EINVAL` for
  /// an empty name or one of `IFNAMSIZ` bytes or more, which the kernel would unbind or cut short.
  package nonisolated static func bind(
    _ socket: Socket,
    toInterface interfaceName: String?,
    family: sa_family_t
  ) throws {
    guard let interfaceName,
          family == sa_family_t(AF_INET) || family == sa_family_t(AF_INET6)
    else { return }
    guard !interfaceName.isEmpty, interfaceName.utf8.count < Int(IFNAMSIZ) else {
      throw Errno.invalidArgument
    }
    try socket.bindTo(device: interfaceName)
  }

  public convenience init(
    address: Data,
    interfaceName: String? = nil,
    timeout: Duration = OcaDevice.DefaultTimeout,
    device: OcaDevice = OcaDevice.shared,
    controlProtocol: OcaControlProtocol = .ocp1,
    logger: Logger = Logger(label: "com.padl.SwiftOCADevice.OcaIORingDeviceEndpoint")
  ) async throws {
    let storage = try sockaddr_storage(bytes: Array(address))
    try await self.init(
      address: storage,
      interfaceName: interfaceName,
      timeout: timeout,
      device: device,
      controlProtocol: controlProtocol,
      logger: logger
    )
  }

  public convenience init(
    path: String,
    timeout: Duration = OcaDevice.DefaultTimeout,
    device: OcaDevice = OcaDevice.shared,
    controlProtocol: OcaControlProtocol = .ocp1,
    logger: Logger = Logger(label: "com.padl.SwiftOCADevice.OcaIORingDeviceEndpoint")
  ) async throws {
    let storage = try sockaddr_un(
      family: sa_family_t(AF_LOCAL),
      presentationAddress: path
    )
    try await self.init(
      address: storage,
      timeout: timeout,
      device: device,
      controlProtocol: controlProtocol,
      logger: logger
    )
  }

  #if canImport(dnssd)
  open nonisolated var serviceType: OcaNetworkAdvertisingServiceType {
    .none
  }
  #endif

  public nonisolated var port: UInt16 {
    (try? address.port) ?? 0
  }

  open func run() async throws {
    if port != 0 {
      #if canImport(dnssd)
      _endpointRegistrarTask = makeBonjourRegistrarTask(for: device)
      #endif
    } else if address.family == AF_LOCAL {
      try? unlinkDomainSocket()
    }
  }

  private nonisolated func unlinkDomainSocket() throws {
    if let presentationAddress = try? address.presentationAddress {
      try unlinkSocketFile(at: presentationAddress)
    }
  }

  public func setMessageTracingEnabled(to value: Bool) {
    enableMessageTracing = value
  }

  deinit {
    #if canImport(dnssd)
    _endpointRegistrarTask?.cancel()
    #endif
    if address.family == AF_LOCAL {
      try? unlinkDomainSocket()
    }
  }
}

@available(*, deprecated, renamed: "OcaIORingStreamDeviceEndpoint")
public typealias Ocp1IORingStreamDeviceEndpoint = OcaIORingStreamDeviceEndpoint

@OcaDevice
public final class OcaIORingStreamDeviceEndpoint: OcaIORingDeviceEndpoint,
  OcaDeviceEndpointPrivate
{
  package typealias ControllerType = OcaIORingStreamController

  var notificationSocket: Socket?

  var _controllers = [ControllerType]()

  override public var controllers: [OcaController] {
    _controllers
  }

  override public func run() async throws {
    logger
      .info("starting \(type(of: self)) (\(controlProtocol)) on \(listeningDescription)")
    try await super.run()
    let socket = try makeSocketAndListen()
    self.socket = socket
    let notificationSocket = try makeNotificationSocket()
    self.notificationSocket = notificationSocket
    repeat {
      do {
        let clients: AnyAsyncSequence<Socket> = try await socket.accept()
        do {
          for try await client in clients {
            Task { [weak self] in
              guard let self else { return }
              guard let controller = try? await OcaIORingStreamController(
                endpoint: self,
                socket: client,
                notificationSocket: notificationSocket
              ) else { return }
              await controller.handle(for: self)
            }
          }
        } catch let error where error as? Errno == Errno.invalidArgument {
          logger.warning(
            "invalid argument when accepting connections, check kernel version supports multishot accept with io_uring"
          )
          break
        }
      } catch {
        logger.info("received error \(error), bailing")
        break
      }
      if Task.isCancelled {
        logger.info("\(type(of: self)) cancelled, stopping")
        break
      }
    } while true
    self.socket = nil
    try await device.remove(endpoint: self)
  }

  private func makeSocketAndListen() throws -> Socket {
    let socket = try Socket(
      ring: ring,
      domain: address.family,
      type: Glibc.SOCK_STREAM,
      protocol: 0
    )

    do {
      switch address.family {
      case sa_family_t(AF_INET6):
        try socket.setIPv6Only()
        fallthrough
      case sa_family_t(AF_INET):
        try socket.setReuseAddr()
        try socket.setTcpNoDelay()
      default:
        break
      }
      try bindToInterface(socket)
      try socket.bind(to: address)
      try socket.listen()
    } catch {
      logger.warning("error \(error), when setting up socket for listening")
      throw error
    }

    return socket
  }

  private func makeNotificationSocket() throws -> Socket {
    try Socket(ring: ring, domain: address.family, type: Glibc.SOCK_DGRAM, protocol: 0)
  }

  #if canImport(dnssd)
  override public nonisolated var serviceType: OcaNetworkAdvertisingServiceType {
    OcaNetworkAdvertisingServiceType.tcp.withControlProtocol(controlProtocol)
  }
  #endif

  package func add(controller: ControllerType) async {
    _controllers.append(controller)
  }

  package func remove(controller: ControllerType) async {
    _controllers.removeAll(where: { $0 == controller })
  }
}

@available(*, deprecated, renamed: "OcaIORingDatagramDeviceEndpoint")
public typealias Ocp1IORingDatagramDeviceEndpoint = OcaIORingDatagramDeviceEndpoint

@OcaDevice
public class OcaIORingDatagramDeviceEndpoint: OcaIORingDeviceEndpoint,
  OcaDeviceEndpointPrivate
{
  package typealias ControllerType = OcaIORingDatagramController

  private let _bufferCount: Int?
  var _controllers = [AnySocketAddress: ControllerType]()

  override public var controllers: [OcaController] {
    _controllers.map(\.1)
  }

  public init(
    address: any SocketAddress,
    interfaceName: String? = nil,
    timeout: Duration = OcaDevice.DefaultTimeout,
    device: OcaDevice = OcaDevice.shared,
    controlProtocol: OcaControlProtocol = .ocp1,
    logger: Logger = Logger(label: "com.padl.SwiftOCADevice.OcaIORingDeviceEndpoint"),
    bufferCount: Int? = nil,
    ring: IORing = .shared
  ) async throws {
    _bufferCount = bufferCount
    try await super.init(
      address: address,
      interfaceName: interfaceName,
      timeout: timeout,
      device: device,
      controlProtocol: controlProtocol,
      logger: logger,
      ring: ring
    )
  }

  public convenience init(
    address: Data,
    interfaceName: String? = nil,
    timeout: Duration = OcaDevice.DefaultTimeout,
    device: OcaDevice = OcaDevice.shared,
    controlProtocol: OcaControlProtocol = .ocp1,
    logger: Logger = Logger(label: "com.padl.SwiftOCADevice.OcaIORingDeviceEndpoint"),
    bufferCount: Int? = nil
  ) async throws {
    let storage = try sockaddr_storage(bytes: Array(address))
    try await self.init(
      address: storage,
      interfaceName: interfaceName,
      timeout: timeout,
      device: device,
      controlProtocol: controlProtocol,
      logger: logger,
      bufferCount: bufferCount
    )
  }

  public convenience init(
    path: String,
    timeout: Duration = OcaDevice.DefaultTimeout,
    device: OcaDevice = OcaDevice.shared,
    controlProtocol: OcaControlProtocol = .ocp1,
    logger: Logger = Logger(label: "com.padl.SwiftOCADevice.OcaIORingDeviceEndpoint"),
    bufferCount: Int? = nil
  ) async throws {
    let storage = try sockaddr_un(
      family: sa_family_t(AF_LOCAL),
      presentationAddress: path
    )
    try await self.init(
      address: storage,
      timeout: timeout,
      device: device,
      controlProtocol: controlProtocol,
      logger: logger,
      bufferCount: bufferCount
    )
  }

  /// `nil` while the table is full: a new peer is ignored until a controller expires.
  func controller(for controllerAddress: AnySocketAddress) -> ControllerType? {
    if let controller = _controllers[controllerAddress] {
      return controller
    }
    guard _controllers.count < OcaMaximumDatagramControllers else { return nil }
    let controller = OcaIORingDatagramController(
      endpoint: self,
      peerAddress: controllerAddress
    )
    logger.info("datagram controller added", controller: controller)
    _controllers[controllerAddress] = controller
    if _controllers.count == OcaMaximumDatagramControllers {
      logger.warning(
        "reached datagram controller limit (\(OcaMaximumDatagramControllers)), ignoring new peers pending expiry"
      )
    }
    return controller
  }

  override public func run() async throws {
    logger
      .info("starting \(type(of: self)) (\(controlProtocol)) on \(listeningDescription)")
    try await super.run()

    let socket = try makeSocket()
    self.socket = socket

    var receiveBufferSize: Int!

    if address.family == AF_UNIX {
      receiveBufferSize = try? Int(socket.getIntegerOption(option: SO_RCVBUF))
    }
    if receiveBufferSize == nil {
      receiveBufferSize = min(maximumPduSize + 1, Ocp1MaximumDatagramPduSize)
    }

    repeat {
      do {
        let messagePdus = try await socket.receiveMessages(
          count: receiveBufferSize,
          capacity: _bufferCount
        )

        for try await messagePdu in messagePdus {
          var controller: ControllerType?

          do {
            controller = try self.controller(for: AnySocketAddress(bytes: messagePdu.name))
            guard let controller else { continue }
            try await handle(messagePduData: messagePdu.buffer, from: controller)
          } catch {
            if let controller {
              await unlockAndRemove(controller: controller)
            }
          }
        }
      } catch let error as Errno {
        // if the IORing has not being sized properly we may receive noBufferSpace
        guard error == Errno.noBufferSpace else { throw error }
      } catch {
        logger
          .error(
            "unexpected error \(error) running \(type(of: self)) event loop on \(address._presentationAddress); no longer servicing requests"
          )
        throw error
      }
    } while !Task.isCancelled

    self.socket = nil
    try await device.remove(endpoint: self)
  }

  private func makeSocket() throws -> Socket {
    let socket = try Socket(
      ring: ring,
      domain: address.family,
      type: Glibc.SOCK_DGRAM,
      protocol: 0
    )

    if address.family == sa_family_t(AF_INET6) {
      try socket.setIPv6Only()
    }
    try bindToInterface(socket)
    try socket.bind(to: address)

    return socket
  }

  func sendOcp1EncodedMessage(_ message: Message) async throws {
    guard let socket else {
      throw Ocp1Error.notConnected
    }
    try await socket.sendMessage(message)
  }

  override public nonisolated var serviceType: OcaNetworkAdvertisingServiceType {
    OcaNetworkAdvertisingServiceType.udp.withControlProtocol(controlProtocol)
  }

  package func add(controller: ControllerType) async {}

  package func remove(controller: ControllerType) async {
    _controllers[controller.peerAddress] = nil
  }
}

#endif
