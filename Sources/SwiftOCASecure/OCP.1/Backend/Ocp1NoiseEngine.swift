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

#if canImport(COpenSSL)

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import SwiftOCA

/// The 16 bytes that name a PSK, written as 32 hex digits. They precede the initiation in
/// the clear, after a version byte, and the two are bound to the handshake by its prologue.
struct Ocp1NoiseKeyIdentifier: Equatable {
  private static let version: UInt8 = 1
  private static let headerLength = 17

  let header: [UInt8]

  init?(_ string: String) {
    guard let bytes = try? [UInt8](hexString: string), bytes.count == Self.headerLength - 1 else {
      return nil
    }
    header = [Self.version] + bytes
  }

  /// That of an initiation, or `nil` if it has none of this version.
  init?(initiation: [UInt8]) {
    guard initiation.count >= Self.headerLength, initiation[0] == Self.version else { return nil }
    header = Array(initiation.prefix(Self.headerLength))
  }

  var prologue: [UInt8] { Array("AES70-Noise".utf8) + header }
}

/// OCP.1 over `Noise_NNpsk0_25519_ChaChaPoly_SHA256` on a byte stream, as AES70 Explorer 2
/// has it. Each message is preceded by its length in two big-endian bytes, and the
/// initiation also by the key's identifier.
package actor Ocp1NoiseEngine: Ocp1SecureStreamEngine {
  package enum Role: Sendable {
    case initiator(Ocp1TLSCredential)
    case responder(identities: [String], provider: any OcaPreSharedKeyProvider)
  }

  private static let lengthPrefixSize = 2
  private static let readBufferSize = 16 * 1024
  private static let maximumPlaintextLength =
    Ocp1NoiseConstants.maximumMessageLength - Ocp1NoiseConstants.tagLength

  private let role: Role
  private var sendCipher: Ocp1NoiseCipher?
  private var receiveCipher: Ocp1NoiseCipher?
  // slices, as taking from the front of one moves nothing
  private var inbound: ArraySlice<UInt8> = []
  private var plaintext: ArraySlice<UInt8> = []
  private var authenticatedIdentity: String?
  /// Counts sessions, so that what was awaited in one isn't taken for part of the next.
  private var session = 0

  package init(role: Role) throws {
    if case let .initiator(credential) = role {
      _ = try Self.key(of: credential)
    }
    self.role = role
  }

  private static func key(
    of credential: Ocp1TLSCredential
  ) throws -> (Ocp1NoiseKeyIdentifier, Ocp1NoiseSecret) {
    let identity: String
    let key: Ocp1NoiseSecret?
    switch credential {
    case let .preSharedKey(_identity, bytes):
      identity = _identity
      key = try? bytes.withUnsafeBytes { try Ocp1NoiseSecret(copying: $0) }
    case let .preSharedKeyProvider(_identity, provider):
      identity = _identity
      key = preSharedKey(forIdentity: identity, provider: provider)
    default:
      throw Ocp1Error.status(.parameterError)
    }
    guard let identifier = Ocp1NoiseKeyIdentifier(identity), let key else {
      throw Ocp1Error.status(.parameterError)
    }
    return (identifier, key)
  }

  /// `nil` for a key that isn't 32 bytes, which TLS can use but Noise cannot.
  private static func preSharedKey(
    forIdentity identity: String,
    provider: any OcaPreSharedKeyProvider
  ) -> Ocp1NoiseSecret? {
    provider.withPreSharedKey(forIdentity: identity) {
      try? Ocp1NoiseSecret(copying: UnsafeRawBufferPointer($0))
    } ?? nil
  }

  package func handshake(
    read networkRead: @Sendable (Int) async throws -> Data,
    write networkWrite: @Sendable (Data) async throws -> Void
  ) async throws {
    guard sendCipher == nil else { return }
    let session = session
    switch role {
    case let .initiator(credential):
      let (identifier, key) = try Self.key(of: credential)
      var handshake = try Ocp1NoiseHandshake(preSharedKey: key, prologue: identifier.prologue)
      try await networkWrite(Self.frame(identifier.header + handshake.writeInitiation()))
      _ = try await handshake.readResponse(Array(readMessage(in: session, read: networkRead)))
      (sendCipher, receiveCipher) = try handshake.split(isInitiator: true)
    case let .responder(identities, provider):
      let initiation = try await Array(readMessage(in: session, read: networkRead))
      var (handshake, identity) = try Self.accept(
        initiation, identities: identities, provider: provider
      )
      try await networkWrite(Self.frame(handshake.writeResponse()))
      guard session == self.session else { throw Ocp1Error.notConnected }
      (sendCipher, receiveCipher) = try handshake.split(isInitiator: false)
      // a replayed initiation gets this far, but can neither read nor send anything after
      authenticatedIdentity = identity
    }
  }

  /// The header names the key, which is the one registered under its identifier in hex.
  private static func accept(
    _ initiation: [UInt8],
    identities: [String],
    provider: any OcaPreSharedKeyProvider
  ) throws -> (Ocp1NoiseHandshake, String) {
    guard let identifier = Ocp1NoiseKeyIdentifier(initiation: initiation) else {
      throw Ocp1NoiseError.malformedMessage
    }
    guard let identity = identities.first(where: { Ocp1NoiseKeyIdentifier($0) == identifier }),
          let key = preSharedKey(forIdentity: identity, provider: provider)
    else { throw Ocp1NoiseError.unknownKeyIdentifier }
    var handshake = try Ocp1NoiseHandshake(preSharedKey: key, prologue: identifier.prologue)
    _ = try handshake.readInitiation(Array(initiation[identifier.header.count...]))
    return (handshake, identity)
  }

  private static func frame(_ message: [UInt8]) -> Data {
    var data = Data(capacity: lengthPrefixSize + message.count)
    data.append(UInt8(message.count >> 8))
    data.append(UInt8(message.count & 0xFF))
    data.append(contentsOf: message)
    return data
  }

  private func readMessage(
    in session: Int,
    read networkRead: @Sendable (Int) async throws -> Data
  ) async throws -> ArraySlice<UInt8> {
    while true {
      if let length = inbound.first.map(Int.init), let low = inbound.dropFirst().first {
        let message = inbound.dropFirst(Self.lengthPrefixSize).prefix(length << 8 | Int(low))
        if message.count == length << 8 | Int(low) {
          inbound = inbound[message.endIndex...]
          return message
        }
      }
      let chunk = try await networkRead(Self.readBufferSize)
      guard !chunk.isEmpty, session == self.session else { throw Ocp1Error.notConnected }
      inbound.append(contentsOf: chunk)
    }
  }

  package func read(
    _ count: Int,
    awaitingAllRead: Bool,
    read networkRead: @Sendable (Int) async throws -> Data,
    write networkWrite: @Sendable (Data) async throws -> Void
  ) async throws -> Data {
    let session = session
    while plaintext.count < (awaitingAllRead ? count : 1) {
      guard let receiveCipher else { throw Ocp1Error.notConnected }
      let message = try await readMessage(in: session, read: networkRead)
      do {
        let opened = try receiveCipher.open(message)
        if plaintext.isEmpty { plaintext = opened[...] } else { plaintext += opened }
      } catch {
        // the stream can't be resynchronised, nor is it to be trusted
        close()
        throw error
      }
    }
    defer { plaintext = plaintext.dropFirst(count) }
    return Data(plaintext.prefix(count))
  }

  package func write(
    _ data: Data,
    read networkRead: @Sendable (Int) async throws -> Data,
    write networkWrite: @Sendable (Data) async throws -> Void
  ) async throws -> Int {
    guard let sendCipher else { throw Ocp1Error.notConnected }
    guard !data.isEmpty else { return 0 }
    let overhead = Self.lengthPrefixSize + Ocp1NoiseConstants.tagLength
    let messages = (data.count - 1) / Self.maximumPlaintextLength + 1
    var outbound = Data(count: data.count + messages * overhead)
    try outbound.withUnsafeMutableBytes { output in
      try data.withUnsafeBytes { input in
        var offset = 0
        for start in stride(from: 0, to: input.count, by: Self.maximumPlaintextLength) {
          let end = min(start + Self.maximumPlaintextLength, input.count)
          let length = UInt16(end - start + Ocp1NoiseConstants.tagLength)
          output.storeBytes(of: length.bigEndian, toByteOffset: offset, as: UInt16.self)
          offset += Self.lengthPrefixSize
          try sendCipher.seal(
            UnsafeRawBufferPointer(rebasing: input[start..<end]),
            into: output.baseAddress! + offset
          )
          offset += Int(length)
        }
      }
    }
    try await networkWrite(outbound)
    return data.count
  }

  /// Noise has no closing message: the peer sees only the end of the stream.
  package func shutdown(
    read networkRead: @Sendable (Int) async throws -> Data,
    write networkWrite: @Sendable (Data) async throws -> Void
  ) async throws {
    close()
  }

  private func close() {
    session += 1
    sendCipher = nil
    receiveCipher = nil
  }

  /// Forgets the last session, ahead of another handshake.
  package func reset() {
    close()
    inbound = []
    plaintext = []
    authenticatedIdentity = nil
  }

  package func peerIdentity() -> OcaPeerIdentity {
    authenticatedIdentity.map { .preSharedKey(identity: $0) } ?? .anonymous
  }
}

#endif
