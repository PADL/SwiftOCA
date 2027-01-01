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

import COpenSSL

// What Noise needs of a cryptographic library; another is used by supplying the same.

func _noiseWipe(_ buffer: UnsafeMutableRawBufferPointer) {
  OPENSSL_cleanse(buffer.baseAddress, buffer.count)
}

func _noiseRandom(_ buffer: UnsafeMutableRawBufferPointer) throws {
  guard RAND_priv_bytes(buffer.baseAddress, CInt(buffer.count)) == 1 else {
    throw Ocp1NoiseError.cryptoFailure
  }
}

func _noiseSHA256(_ parts: [UInt8]...) throws -> [UInt8] {
  let input = parts.flatMap { $0 }
  var digest = [UInt8](repeating: 0, count: 32)
  guard EVP_Digest(input, input.count, &digest, nil, EVP_sha256(), nil) == 1 else {
    throw Ocp1NoiseError.cryptoFailure
  }
  return digest
}

func _noiseHMAC(
  key: Ocp1NoiseSecret,
  _ data: UnsafeRawBufferPointer
) throws -> Ocp1NoiseSecret {
  try Ocp1NoiseSecret { out in
    let result = key.withBytes { key in
      // null data is an error to some versions, so an empty input points at the key
      HMAC(
        EVP_sha256(),
        key.baseAddress,
        CInt(key.count),
        (data.baseAddress ?? key.baseAddress)?.assumingMemoryBound(to: UInt8.self),
        data.count,
        out.bindMemory(to: UInt8.self).baseAddress,
        nil
      )
    }
    guard result != nil else { throw Ocp1NoiseError.cryptoFailure }
  }
}

final class Ocp1NoiseKeyPair {
  private let key: OpaquePointer
  let publicKey: [UInt8]

  init(privateKey: Ocp1NoiseSecret) throws {
    guard let key = privateKey.withBytes({
      EVP_PKEY_new_raw_private_key(
        EVP_PKEY_X25519, nil, $0.bindMemory(to: UInt8.self).baseAddress, $0.count
      )
    }) else { throw Ocp1NoiseError.cryptoFailure }
    self.key = key
    var length = Ocp1NoiseConstants.keyLength
    var publicKey = [UInt8](repeating: 0, count: length)
    let result = EVP_PKEY_get_raw_public_key(key, &publicKey, &length)
    self.publicKey = publicKey
    guard result == 1 else { throw Ocp1NoiseError.cryptoFailure }
  }

  /// OpenSSL refuses a low-order peer key, whose shared secret would be all zero.
  func sharedSecret(with peerPublicKey: [UInt8]) throws -> Ocp1NoiseSecret {
    guard let peer = EVP_PKEY_new_raw_public_key(
      EVP_PKEY_X25519, nil, peerPublicKey, peerPublicKey.count
    ) else { throw Ocp1NoiseError.cryptoFailure }
    defer { EVP_PKEY_free(peer) }
    guard let context = EVP_PKEY_CTX_new(key, nil) else { throw Ocp1NoiseError.cryptoFailure }
    defer { EVP_PKEY_CTX_free(context) }
    return try Ocp1NoiseSecret { out in
      var length = out.count
      guard EVP_PKEY_derive_init(context) == 1,
            EVP_PKEY_derive_set_peer(context, peer) == 1,
            EVP_PKEY_derive(
              context, out.bindMemory(to: UInt8.self).baseAddress, &length
            ) == 1,
            length == out.count
      else {
        ERR_clear_error()
        throw Ocp1NoiseError.cryptoFailure
      }
    }
  }

  deinit { EVP_PKEY_free(key) }
}

/// ChaCha20-Poly1305 under one key, in one direction. The caller sees to the nonces.
final class Ocp1NoiseAEAD {
  private let context: OpaquePointer
  private let direction: CInt

  init(key: Ocp1NoiseSecret, sealing: Bool) throws {
    guard let context = EVP_CIPHER_CTX_new() else { throw Ocp1NoiseError.cryptoFailure }
    self.context = context
    direction = sealing ? 1 : 0
    let result = key.withBytes {
      EVP_CipherInit_ex(
        context,
        EVP_chacha20_poly1305(),
        nil,
        $0.bindMemory(to: UInt8.self).baseAddress,
        nil,
        direction
      )
    }
    guard result == 1 else { throw Ocp1NoiseError.cryptoFailure }
  }

  private func update(
    _ input: UnsafeRawBufferPointer,
    into output: UnsafeMutableRawPointer?
  ) throws {
    guard !input.isEmpty else { return }
    var length: CInt = 0
    guard EVP_CipherUpdate(
      context,
      output?.assumingMemoryBound(to: UInt8.self),
      &length,
      input.bindMemory(to: UInt8.self).baseAddress,
      CInt(input.count)
    ) == 1, Int(length) == input.count else { throw Ocp1NoiseError.cryptoFailure }
  }

  private func begin(nonce: UnsafeRawBufferPointer, associatedData: [UInt8]) throws {
    guard EVP_CipherInit_ex(
      context, nil, nil, nil, nonce.bindMemory(to: UInt8.self).baseAddress, direction
    ) == 1 else { throw Ocp1NoiseError.cryptoFailure }
    // associated data is what is given no output
    try associatedData.withUnsafeBytes { try update($0, into: nil) }
  }

  /// A stream cipher has no final block, so this writes nothing to its scratch space.
  private func finish() -> Bool {
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16) { scratch in
      var length: CInt = 0
      return EVP_CipherFinal_ex(context, scratch.baseAddress, &length) == 1
    }
  }

  /// Writes the ciphertext and then the tag to `output`, which has room for both.
  func seal(
    _ plaintext: UnsafeRawBufferPointer,
    nonce: UnsafeRawBufferPointer,
    associatedData: [UInt8],
    into output: UnsafeMutableRawPointer
  ) throws {
    try begin(nonce: nonce, associatedData: associatedData)
    try update(plaintext, into: output)
    guard finish(), EVP_CIPHER_CTX_ctrl(
      context,
      EVP_CTRL_AEAD_GET_TAG,
      CInt(Ocp1NoiseConstants.tagLength),
      output + plaintext.count
    ) == 1 else { throw Ocp1NoiseError.cryptoFailure }
  }

  /// Writes the plaintext to `output`, where it is not to be used if this throws.
  func open(
    _ ciphertext: UnsafeRawBufferPointer,
    tag: UnsafeRawPointer,
    nonce: UnsafeRawBufferPointer,
    associatedData: [UInt8],
    into output: UnsafeMutableRawPointer?
  ) throws {
    try begin(nonce: nonce, associatedData: associatedData)
    try update(ciphertext, into: output)
    // OpenSSL only reads the tag, though its prototype does not say so
    guard EVP_CIPHER_CTX_ctrl(
      context,
      EVP_CTRL_AEAD_SET_TAG,
      CInt(Ocp1NoiseConstants.tagLength),
      UnsafeMutableRawPointer(mutating: tag)
    ) == 1 else { throw Ocp1NoiseError.cryptoFailure }
    guard finish() else {
      ERR_clear_error()
      throw Ocp1NoiseError.authenticationFailed
    }
  }

  deinit { EVP_CIPHER_CTX_free(context) }
}

#endif
