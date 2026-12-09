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

#if canImport(COpenSSL) && canImport(IORing)

import COpenSSL
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Glibc
public import IORing
internal import IORingUtils
import SocketAddress
@_spi(SwiftOCAPrivate)
import SwiftOCA
import Synchronization
import struct SystemPackage.Errno

fileprivate extension Errno {
  var mappedError: Error {
    switch self {
    case .connectionRefused, .connectionReset, .brokenPipe:
      Ocp1Error.notConnected
    default:
      self
    }
  }
}

/// OCP.1 TLS-secured TCP connection. The socket is owned on the Swift side;
/// `Ocp1OpenSSLEngine` only sees the memory BIO pair we pump.
public final class Ocp1OpenSSLConnection: OcaConnection, OcaMutableSocketAddressConnection {
  private let _ring: IORing
  package let _deviceAddressState: Mutex<OcaDeviceAddressState>
  private let _socket: Mutex<Socket?> = .init(nil)
  private let _credential: Ocp1TLSCredential?
  private let _engine: Ocp1OpenSSLEngine
  private let _peerPublicKeyPin: Mutex<Data?> = .init(nil)

  override public var connectionPrefix: String {
    "\(OcaSecureTcpConnectionPrefix)/\(_currentPresentationAddress)"
  }

  override public var isDatagram: Bool { false }
  override public var hasTransportLayerSecurity: Bool { true }

  /// SHA-256 over the device certificate's DER SubjectPublicKeyInfo (RFC 7469
  /// pin-sha256) from the last completed handshake; `nil` before one, or for
  /// PSK. Record it on first use and pass it in `.publicKeyPins` thereafter.
  public nonisolated var peerPublicKeyPin: Data? {
    _peerPublicKeyPin.withLock { $0 }
  }

  private init(
    addressState: OcaDeviceAddressState,
    credential: Ocp1TLSCredential?,
    hostname: String?,
    trustRoots: Ocp1TLSTrustRoots?,
    revocation: Ocp1TLSRevocationOptions,
    options: OcaConnectionOptions,
    ring: IORing
  ) throws {
    _deviceAddressState = Mutex(addressState)
    _ring = ring
    _credential = credential
    let verifyPeer = !options.flags.contains(.disableCertificateVerification)
    _engine = try Ocp1OpenSSLEngine(
      mode: .client,
      credential: credential,
      verifyPeer: verifyPeer,
      hostname: hostname,
      trustRoots: trustRoots,
      revocation: revocation
    )
    super.init(options: options)
  }

  /// Connect to a pre-resolved address. `sniHostname` sets the TLS server name
  /// (SNI / certificate verification) *only* — the transport still connects to
  /// `deviceAddress`. Prefer ``init(host:port:credential:trustRoots:revocation:options:ring:)``,
  /// which derives the server name from `host`; this `package` initializer
  /// exists for callers that have already resolved the address.
  package convenience init(
    deviceAddress: Data,
    credential: Ocp1TLSCredential?,
    sniHostname: String? = nil,
    trustRoots: Ocp1TLSTrustRoots? = nil,
    revocation: Ocp1TLSRevocationOptions = .disabled,
    options: OcaConnectionOptions = OcaConnectionOptions(),
    ring: IORing = .shared
  ) throws {
    try self.init(
      addressState: OcaDeviceAddressState(addresses: [AnySocketAddress(deviceAddress.socketAddress)]),
      credential: credential,
      hostname: sniHostname,
      trustRoots: trustRoots,
      revocation: revocation,
      options: options,
      ring: ring
    )
  }

  /// Multi-address variant of ``init(deviceAddress:credential:sniHostname:trustRoots:revocation:options:ring:)``.
  /// `sniHostname` is the TLS server name (SNI / certificate verification) only.
  package convenience init(
    deviceAddresses: [Data],
    credential: Ocp1TLSCredential?,
    sniHostname: String? = nil,
    trustRoots: Ocp1TLSTrustRoots? = nil,
    revocation: Ocp1TLSRevocationOptions = .disabled,
    options: OcaConnectionOptions = OcaConnectionOptions(),
    ring: IORing = .shared
  ) throws {
    try self.init(
      addressState: OcaDeviceAddressState(
        addresses: deviceAddresses.compactMap { try? $0.socketAddress }.map { AnySocketAddress($0) }
      ),
      credential: credential,
      hostname: sniHostname,
      trustRoots: trustRoots,
      revocation: revocation,
      options: options,
      ring: ring
    )
  }

  /// Connect to `host`:`port`, resolved to candidate addresses on each connect
  /// attempt. `host` is also the TLS server name (SNI / certificate verification).
  /// A `nil` credential presents no client certificate and only authenticates
  /// the device's.
  public convenience init(
    host: String,
    port: UInt16,
    credential: Ocp1TLSCredential?,
    trustRoots: Ocp1TLSTrustRoots? = nil,
    revocation: Ocp1TLSRevocationOptions = .disabled,
    options: OcaConnectionOptions = OcaConnectionOptions(),
    ring: IORing = .shared
  ) throws {
    try self.init(
      addressState: OcaDeviceAddressState(networkAddress: Ocp1NetworkAddress(address: host, port: port)),
      credential: credential,
      hostname: host,
      trustRoots: trustRoots,
      revocation: revocation,
      options: options,
      ring: ring
    )
  }

  public convenience init(
    path: String,
    credential: Ocp1TLSCredential?,
    options: OcaConnectionOptions = OcaConnectionOptions(),
    ring: IORing = .shared
  ) throws {
    try self.init(
      addressState: OcaDeviceAddressState(addresses: [AnySocketAddress(sockaddr_un(
        family: sa_family_t(AF_LOCAL),
        presentationAddress: path
      ))]),
      credential: credential,
      hostname: nil,
      trustRoots: nil,
      revocation: .disabled,
      options: options,
      ring: ring
    )
  }

  override public var localAddress: Data? {
    guard let socket = _socket.withLock({ $0 }) else { return nil }
    return try? AnySocketAddress(socket.localAddress).data
  }

  override public func connectDevice() async throws {
    try await _connectFirstReachableDeviceAddress()
    try await super.connectDevice()
  }

  package func _connectDevice(to deviceAddress: AnySocketAddress) async throws {
    // Engine carries SSL state across attempts; reset before each so a
    // prior failed handshake (or candidate) can't bleed into the next.
    await _engine.reset()
    _peerPublicKeyPin.withLock { $0 = nil }
    let socket = try Socket(
      ring: _ring,
      domain: deviceAddress.family,
      type: Glibc.SOCK_STREAM,
      protocol: 0
    )
    if deviceAddress.family == AF_INET || deviceAddress.family == AF_INET6 {
      try socket.setTcpNoDelay()
    }
    do {
      try await socket.connect(to: deviceAddress)
    } catch let error as Errno {
      throw error.mappedError
    }
    _socket.withLock { $0 = socket }

    let (read, write) = Self.makeTransportClosures(socket)
    do {
      try await _engine.handshake(read: read, write: write)
    } catch {
      // Drop the socket so a failed handshake doesn't leave half-init
      // transport state visible to later operations.
      _socket.withLock { $0 = nil }
      throw error
    }
    let pin = await _engine.peerPublicKeyPin()
    _peerPublicKeyPin.withLock { $0 = pin }
  }

  override public func disconnectDevice() async throws {
    let socket = _socket.withLock { (slot: inout Socket?) -> Socket? in
      let s = slot
      slot = nil
      return s
    }
    if let socket {
      let (read, write) = Self.makeTransportClosures(socket)
      try? await _engine.shutdown(read: read, write: write)
    }
    try await super.disconnectDevice()
  }

  override public func read(_ length: Int, awaitingAllRead: Bool) async throws -> Data {
    guard let socket = _socket.withLock({ $0 }) else {
      throw Ocp1Error.notConnected
    }
    let (read, write) = Self.makeTransportClosures(socket)
    do {
      return try await _engine.read(
        length,
        awaitingAllRead: awaitingAllRead,
        read: read,
        write: write
      )
    } catch let error as Errno {
      throw error.mappedError
    }
  }

  override public func write(_ data: Data) async throws -> Int {
    guard let socket = _socket.withLock({ $0 }) else {
      throw Ocp1Error.notConnected
    }
    let (read, write) = Self.makeTransportClosures(socket)
    do {
      return try await _engine.write(data, read: read, write: write)
    } catch let error as Errno {
      throw error.mappedError
    }
  }

  /// Wrap a `Socket` (Sendable value type) in the @Sendable read/write
  /// closures the engine pumps through.
  private static func makeTransportClosures(
    _ socket: Socket
  ) -> (
    read: @Sendable (Int) async throws -> Data,
    write: @Sendable (Data) async throws -> Void
  ) {
    let read: @Sendable (Int) async throws -> Data = { count in
      try await Data(socket.read(count: count, awaitingAllRead: false))
    }
    let write: @Sendable (Data) async throws -> Void = { data in
      _ = try await socket.write(Array(data), count: data.count, awaitingAllWritten: true)
    }
    return (read, write)
  }
}

#endif
