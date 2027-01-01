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

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import SwiftOCA

/// What a secure stream connection or controller asks of its channel, TLS or Noise. The
/// caller owns the socket, and serialises its writes.
package protocol Ocp1SecureStreamEngine: Actor {
  func handshake(
    read networkRead: @Sendable (Int) async throws -> Data,
    write networkWrite: @Sendable (Data) async throws -> Void
  ) async throws

  func read(
    _ count: Int,
    awaitingAllRead: Bool,
    read networkRead: @Sendable (Int) async throws -> Data,
    write networkWrite: @Sendable (Data) async throws -> Void
  ) async throws -> Data

  func write(
    _ data: Data,
    read networkRead: @Sendable (Int) async throws -> Data,
    write networkWrite: @Sendable (Data) async throws -> Void
  ) async throws -> Int

  func shutdown(
    read networkRead: @Sendable (Int) async throws -> Data,
    write networkWrite: @Sendable (Data) async throws -> Void
  ) async throws

  func peerIdentity() -> OcaPeerIdentity

  /// Forgets the last session, ahead of another handshake.
  func reset()
}

#if canImport(COpenSSL) && canImport(IORing)
extension Ocp1OpenSSLEngine: Ocp1SecureStreamEngine {}
#endif
