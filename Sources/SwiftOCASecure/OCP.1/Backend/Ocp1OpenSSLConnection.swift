//
// Copyright (c) 2026-2027 PADL Software Pty Ltd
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
import SocketAddress
@_spi(SwiftOCAPrivate)
import SwiftOCA
import Synchronization

/// OCP.1 TLS-secured TCP connection. The socket is owned on the Swift side;
/// `Ocp1OpenSSLEngine` only sees the memory BIO pair we pump.
public final class Ocp1OpenSSLConnection: Ocp1SecureStreamConnection {
  private let _engine: Ocp1OpenSSLEngine
  private let _peerPublicKeyPin: Mutex<Data?> = .init(nil)

  override public var connectionPrefix: String {
    "\(OcaSecureTcpConnectionPrefix)/\(_currentPresentationAddress)"
  }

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
    let verifyPeer = !options.flags.contains(.disableCertificateVerification)
    _engine = try Ocp1OpenSSLEngine(
      mode: .client,
      credential: credential,
      verifyPeer: verifyPeer,
      hostname: hostname,
      trustRoots: trustRoots,
      revocation: revocation
    )
    super.init(addressState: addressState, engine: _engine, options: options, ring: ring)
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

  override package func _connectDevice(to deviceAddress: AnySocketAddress) async throws {
    _peerPublicKeyPin.withLock { $0 = nil }
    try await super._connectDevice(to: deviceAddress)
    let pin = await _engine.peerPublicKeyPin()
    _peerPublicKeyPin.withLock { $0 = pin }
  }
}

#endif
