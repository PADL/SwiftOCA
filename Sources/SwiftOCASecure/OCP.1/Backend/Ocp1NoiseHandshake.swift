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

// the primitives are in Ocp1NoiseOpenSSLCrypto.swift; nothing here is particular to OpenSSL
#if canImport(COpenSSL)

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

package enum Ocp1NoiseError: Error, Equatable {
  /// A message failed authentication: a different PSK or prologue, or tampering.
  case authenticationFailed
  /// No usable PSK is registered under the identifier the initiator sent.
  case unknownKeyIdentifier
  case malformedMessage
  case invalidKeyLength
  case nonceExhausted
  case cryptoFailure
}

/// Sizes fixed by `25519_ChaChaPoly_SHA256`. A Noise PSK is always 32 bytes.
package enum Ocp1NoiseConstants {
  package static let protocolName = "Noise_NNpsk0_25519_ChaChaPoly_SHA256"
  package static let keyLength = 32
  package static let tagLength = 16
  package static let maximumMessageLength = 65535
}

/// 32 bytes of key material, wiped when the last reference goes.
package final class Ocp1NoiseSecret {
  private let storage: UnsafeMutableRawBufferPointer

  init(_ initialize: (UnsafeMutableRawBufferPointer) throws -> ()) rethrows {
    storage = .allocate(byteCount: Ocp1NoiseConstants.keyLength, alignment: 16)
    storage.initializeMemory(as: UInt8.self, repeating: 0)
    try initialize(storage)
  }

  package convenience init(copying bytes: UnsafeRawBufferPointer) throws {
    guard bytes.count == Ocp1NoiseConstants.keyLength else {
      throw Ocp1NoiseError.invalidKeyLength
    }
    self.init { $0.copyMemory(from: bytes) }
  }

  static func random() throws -> Ocp1NoiseSecret {
    try Ocp1NoiseSecret { try _noiseRandom($0) }
  }

  /// Scoped, because a pointer that outlived the last reference would find the key wiped.
  func withBytes<T>(_ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
    try withExtendedLifetime(self) { try body(UnsafeRawBufferPointer(storage)) }
  }

  deinit {
    _noiseWipe(storage)
    storage.deallocate()
  }
}

/// One direction of a session: its key, and its implicit, counting nonce.
package final class Ocp1NoiseCipher {
  package enum Direction { case open, seal }

  private let aead: Ocp1NoiseAEAD
  private var nonce: UInt64 = 0

  init(key: Ocp1NoiseSecret, direction: Direction) throws {
    aead = try Ocp1NoiseAEAD(key: key, sealing: direction == .seal)
  }

  /// 32 zero bits and then the count, little-endian. A nonce is spent even if its use fails.
  private func withNextNonce(_ body: (UnsafeRawBufferPointer) throws -> ()) throws {
    // 2^64-1 is reserved by the specification
    guard nonce < UInt64.max else { throw Ocp1NoiseError.nonceExhausted }
    let words = (
      UInt32(0),
      UInt32(truncatingIfNeeded: nonce).littleEndian,
      UInt32(truncatingIfNeeded: nonce >> 32).littleEndian
    )
    nonce += 1
    try withUnsafeBytes(of: words, body)
  }

  /// Writes `plaintext`, sealed, to `output`, which has room for it and its tag.
  func seal(
    _ plaintext: UnsafeRawBufferPointer,
    associatedData: [UInt8] = [],
    into output: UnsafeMutableRawPointer
  ) throws {
    try withNextNonce {
      try aead.seal(plaintext, nonce: $0, associatedData: associatedData, into: output)
    }
  }

  package func seal(_ plaintext: [UInt8], associatedData: [UInt8] = []) throws -> [UInt8] {
    let length = plaintext.count + Ocp1NoiseConstants.tagLength
    return try [UInt8](unsafeUninitializedCapacity: length) { output, count in
      try plaintext.withUnsafeBytes {
        try seal($0, associatedData: associatedData, into: UnsafeMutableRawPointer(output.baseAddress!))
      }
      count = length
    }
  }

  package func open(
    _ message: ArraySlice<UInt8>,
    associatedData: [UInt8] = []
  ) throws -> [UInt8] {
    let length = message.count - Ocp1NoiseConstants.tagLength
    guard length >= 0 else { throw Ocp1NoiseError.malformedMessage }
    return try [UInt8](unsafeUninitializedCapacity: length) { output, count in
      try message.withUnsafeBytes { message in
        try withNextNonce {
          try aead.open(
            UnsafeRawBufferPointer(rebasing: message[..<length]),
            tag: message.baseAddress! + length,
            nonce: $0,
            associatedData: associatedData,
            into: output.baseAddress.map { UnsafeMutableRawPointer($0) }
          )
        }
      }
      count = length
    }
  }
}

/// The specification's HKDF (§4.3), with two or three outputs.
private func _hkdf(
  chainingKey: Ocp1NoiseSecret,
  input: UnsafeRawBufferPointer,
  outputs: Int
) throws -> [Ocp1NoiseSecret] {
  let temporaryKey = try _noiseHMAC(key: chainingKey, input)
  var result: [Ocp1NoiseSecret] = []
  for index in 1...outputs {
    let previous = result.last
    let length = previous == nil ? 1 : Ocp1NoiseConstants.keyLength + 1
    let block = UnsafeMutableRawBufferPointer.allocate(byteCount: length, alignment: 1)
    defer {
      _noiseWipe(block)
      block.deallocate()
    }
    previous?.withBytes { block.copyMemory(from: $0) }
    block[length - 1] = UInt8(index)
    try result.append(_noiseHMAC(key: temporaryKey, UnsafeRawBufferPointer(block)))
  }
  return result
}

// MARK: - Handshake

/// `Noise_NNpsk0_25519_ChaChaPoly_SHA256` (Noise revision 34):
///
///     -> psk, e
///     <- e, ee
///
/// Each side makes one, and calls the two message methods of its role in order, then `split()`.
package struct Ocp1NoiseHandshake {
  private var chainingKey: Ocp1NoiseSecret
  package private(set) var handshakeHash: [UInt8]
  /// The key of the one payload that follows each `MixKey`, whose nonce is thus always zero.
  private var payloadKey: Ocp1NoiseSecret?
  private let preSharedKey: Ocp1NoiseSecret
  private let ephemeral: Ocp1NoiseKeyPair
  private var remoteEphemeral: [UInt8] = []

  /// `ephemeralPrivateKey` is for test vectors only; it is otherwise generated.
  package init(
    preSharedKey: Ocp1NoiseSecret,
    prologue: [UInt8] = [],
    ephemeralPrivateKey: Ocp1NoiseSecret? = nil
  ) throws {
    self.preSharedKey = preSharedKey
    ephemeral = try Ocp1NoiseKeyPair(privateKey: ephemeralPrivateKey ?? .random())
    // the protocol name is longer than a hash, so is hashed rather than padded
    let initial = try _noiseSHA256(Array(Ocp1NoiseConstants.protocolName.utf8))
    chainingKey = try initial.withUnsafeBytes { try Ocp1NoiseSecret(copying: $0) }
    handshakeHash = try _noiseSHA256(initial, prologue)
  }

  private mutating func mixHash(_ data: [UInt8]) throws {
    handshakeHash = try _noiseSHA256(handshakeHash, data)
  }

  private mutating func mixKey(_ input: UnsafeRawBufferPointer) throws {
    let keys = try _hkdf(chainingKey: chainingKey, input: input, outputs: 2)
    (chainingKey, payloadKey) = (keys[0], keys[1])
  }

  /// The `psk` token.
  private mutating func mixPreSharedKey() throws {
    let keys = try preSharedKey.withBytes {
      try _hkdf(chainingKey: chainingKey, input: $0, outputs: 3)
    }
    chainingKey = keys[0]
    try mixHash(keys[1].withBytes { Array($0) })
    payloadKey = keys[2]
  }

  /// The `e` token, which under a PSK is mixed into the key as well as the hash.
  private mutating func mixEphemeral(_ publicKey: [UInt8]) throws {
    try mixHash(publicKey)
    try publicKey.withUnsafeBytes { try mixKey($0) }
  }

  /// The `ee` token.
  private mutating func mixSharedSecret() throws {
    try ephemeral.sharedSecret(with: remoteEphemeral).withBytes { try mixKey($0) }
  }

  private mutating func takePayloadKey() throws -> Ocp1NoiseSecret {
    guard let key = payloadKey else { throw Ocp1NoiseError.cryptoFailure }
    payloadKey = nil
    return key
  }

  private mutating func sealPayload(_ payload: [UInt8]) throws -> [UInt8] {
    let sealed = try Ocp1NoiseCipher(key: takePayloadKey(), direction: .seal)
      .seal(payload, associatedData: handshakeHash)
    try mixHash(sealed)
    return sealed
  }

  private mutating func openPayload(_ sealed: [UInt8]) throws -> [UInt8] {
    let payload = try Ocp1NoiseCipher(key: takePayloadKey(), direction: .open)
      .open(sealed[...], associatedData: handshakeHash)
    try mixHash(sealed)
    return payload
  }

  private mutating func readEphemeral(_ message: [UInt8]) throws -> [UInt8] {
    guard message.count >= Ocp1NoiseConstants.keyLength + Ocp1NoiseConstants.tagLength else {
      throw Ocp1NoiseError.malformedMessage
    }
    remoteEphemeral = Array(message.prefix(Ocp1NoiseConstants.keyLength))
    try mixEphemeral(remoteEphemeral)
    return Array(message.dropFirst(Ocp1NoiseConstants.keyLength))
  }

  package mutating func writeInitiation(payload: [UInt8] = []) throws -> [UInt8] {
    try mixPreSharedKey()
    try mixEphemeral(ephemeral.publicKey)
    return try ephemeral.publicKey + sealPayload(payload)
  }

  /// Throws `authenticationFailed` if the initiator holds another PSK.
  package mutating func readInitiation(_ message: [UInt8]) throws -> [UInt8] {
    try mixPreSharedKey()
    return try openPayload(readEphemeral(message))
  }

  package mutating func writeResponse(payload: [UInt8] = []) throws -> [UInt8] {
    try mixEphemeral(ephemeral.publicKey)
    try mixSharedSecret()
    return try ephemeral.publicKey + sealPayload(payload)
  }

  package mutating func readResponse(_ message: [UInt8]) throws -> [UInt8] {
    let sealed = try readEphemeral(message)
    try mixSharedSecret()
    return try openPayload(sealed)
  }

  /// The transport ciphers, once both messages have passed.
  package func split(
    isInitiator: Bool
  ) throws -> (send: Ocp1NoiseCipher, receive: Ocp1NoiseCipher) {
    let keys = try _hkdf(
      chainingKey: chainingKey,
      input: UnsafeRawBufferPointer(start: nil, count: 0),
      outputs: 2
    )
    return try (
      Ocp1NoiseCipher(key: keys[isInitiator ? 0 : 1], direction: .seal),
      Ocp1NoiseCipher(key: keys[isInitiator ? 1 : 0], direction: .open)
    )
  }
}

#endif
