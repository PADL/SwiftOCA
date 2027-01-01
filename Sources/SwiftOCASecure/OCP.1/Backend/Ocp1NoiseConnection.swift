//
// Copyright (c) 2027 PADL Software Pty Ltd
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

public import IORing
import SwiftOCA

/// Connection-prefix shown in logging for Noise-secured TCP transports.
public let OcaNoiseTcpConnectionPrefix = "ocanoise/tcp"

/// OCP.1 over TCP secured by `Noise_NNpsk0_25519_ChaChaPoly_SHA256`. Not part of AES70.
/// Its X25519 key exchange is on a curve size NIST has deprecated; TLS can use P-384.
public final class Ocp1NoiseConnection: Ocp1SecureStreamConnection {
  override public var connectionPrefix: String {
    "\(OcaNoiseTcpConnectionPrefix)/\(_currentPresentationAddress)"
  }

  /// `credential` is a pre-shared key of exactly 32 bytes. Its identity is 32 hex digits,
  /// and is sent in the clear.
  public init(
    host: String,
    port: UInt16,
    credential: Ocp1TLSCredential,
    options: OcaConnectionOptions = OcaConnectionOptions(),
    ring: IORing = .shared
  ) throws {
    try super.init(
      addressState: OcaDeviceAddressState(
        networkAddress: Ocp1NetworkAddress(address: host, port: port)
      ),
      engine: Ocp1NoiseEngine(role: .initiator(credential)),
      options: options,
      ring: ring
    )
  }
}

#endif
