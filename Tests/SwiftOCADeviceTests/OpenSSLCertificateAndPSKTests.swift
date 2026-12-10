//
// Copyright (c) 2026 PADL Software Pty Ltd
//
// Licensed under the Apache License, Version 2.0 (the License);
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//

#if os(Linux)
#if canImport(COpenSSL) && canImport(IORing)

import COpenSSL
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
@_spi(SwiftOCAPrivate)
import SwiftOCA
import SwiftOCASecure
@preconcurrency import XCTest

/// A server holding a P-384 device certificate and a PSK provider, driven
/// over an in-memory pipe by a bare OpenSSL client that the engine cannot
/// stand in for: a TLS 1.2 ceiling and a single fixed cipher suite.
final class OpenSSLCertificateAndPSKTests: XCTestCase {
  private func serverEngine(_ fixture: TLSCertificateFixture) throws -> Ocp1OpenSSLEngine {
    try Ocp1OpenSSLEngine(
      mode: .server,
      credential: .certificatePEM(
        certificate: fixture.certificatePEM,
        privateKey: fixture.privateKeyPEM
      ),
      serverPSKProvider: FixturePSKProvider()
    )
  }

  /// Handshake a bare client against `server`; returns the client's
  /// negotiated (version, cipher) and the server's view of the peer.
  private func handshake(
    client: @escaping @Sendable () throws -> RawOpenSSLClient,
    server: Ocp1OpenSSLEngine
  ) async throws -> (CInt, String, OcaPeerIdentity) {
    let (clientPipe, serverPipe) = PipeByteStream.makePair()
    async let clientResult: (CInt, String) = {
      let raw = try client()
      try await raw.handshake(over: clientPipe)
      return (raw.protocolVersion, raw.cipherName)
    }()
    async let serverResult: OcaPeerIdentity = {
      try await server.handshake(
        read: { c in try await serverPipe.read(count: c, awaitingAllRead: false) },
        write: { d in try await serverPipe.write(d) }
      )
      return await server.peerIdentity()
    }()
    let ((version, cipher), identity) = try await (clientResult, serverResult)
    return (version, cipher, identity)
  }

  func testTLS12ClientLimitedToMandatedPSKSuiteConnectsToCertificateServer() async throws {
    let server = try serverEngine(TLSCertificateFixture())
    let (version, cipher, identity) = try await handshake(
      client: {
        try RawOpenSSLClient(
          maxVersion: TLS1_2_VERSION,
          cipherList: "DHE-PSK-AES128-CBC-SHA",
          preSharedKey: true
        )
      },
      server: server
    )
    XCTAssertEqual(version, TLS1_2_VERSION)
    XCTAssertEqual(cipher, "DHE-PSK-AES128-CBC-SHA")
    XCTAssertEqual(identity, .preSharedKey(identity: OcaPreSharedKeyIdentityHint))
  }

  /// Without server DH parameters OpenSSL never selects a DHE suite.
  func testTLS12ClientLimitedToMandatedPSKSuiteConnectsToPSKServer() async throws {
    let server = try Ocp1OpenSSLEngine(
      mode: .server,
      credential: nil,
      serverPSKProvider: FixturePSKProvider()
    )
    let (version, cipher, identity) = try await handshake(
      client: {
        try RawOpenSSLClient(
          maxVersion: TLS1_2_VERSION,
          cipherList: "DHE-PSK-AES128-CBC-SHA",
          preSharedKey: true
        )
      },
      server: server
    )
    XCTAssertEqual(version, TLS1_2_VERSION)
    XCTAssertEqual(cipher, "DHE-PSK-AES128-CBC-SHA")
    XCTAssertEqual(identity, .preSharedKey(identity: OcaPreSharedKeyIdentityHint))
  }

  /// Automatic DH follows the security level; a level-1 server would offer
  /// a 1024-bit group for AES-128. The client accepts any group (level 0).
  func testMandatedPSKSuiteUsesDHGroupAtLeast2048Bits() async throws {
    let server = try Ocp1OpenSSLEngine(
      mode: .server,
      credential: nil,
      serverPSKProvider: FixturePSKProvider()
    )
    let (clientPipe, serverPipe) = PipeByteStream.makePair()
    async let dhBits: CInt = {
      let raw = try RawOpenSSLClient(
        maxVersion: TLS1_2_VERSION,
        cipherList: "DHE-PSK-AES128-CBC-SHA:@SECLEVEL=0",
        preSharedKey: true
      )
      try await raw.handshake(over: clientPipe)
      XCTAssertEqual(raw.cipherName, "DHE-PSK-AES128-CBC-SHA")
      return raw.peerTemporaryKeyBits
    }()
    async let serverDone: Void = server.handshake(
      read: { c in try await serverPipe.read(count: c, awaitingAllRead: false) },
      write: { d in try await serverPipe.write(d) }
    )
    let (bits, _) = try await (dhBits, serverDone)
    XCTAssertGreaterThanOrEqual(bits, 2048)
  }

  func testTLS13ClientAuthenticatesP384Certificate() async throws {
    let server = try serverEngine(TLSCertificateFixture())
    let (version, cipher, identity) = try await handshake(
      client: { try RawOpenSSLClient(maxVersion: TLS1_3_VERSION, cipherList: nil) },
      server: server
    )
    XCTAssertEqual(version, TLS1_3_VERSION)
    XCTAssertTrue(cipher.hasPrefix("TLS_"), cipher)
    XCTAssertEqual(identity, .anonymous)
  }

  func testTLS12ClientAuthenticatesP384Certificate() async throws {
    let server = try serverEngine(TLSCertificateFixture())
    let (version, cipher, _) = try await handshake(
      client: {
        try RawOpenSSLClient(
          maxVersion: TLS1_2_VERSION,
          cipherList: "ECDHE-ECDSA-AES256-GCM-SHA384"
        )
      },
      server: server
    )
    XCTAssertEqual(version, TLS1_2_VERSION)
    XCTAssertEqual(cipher, "ECDHE-ECDSA-AES256-GCM-SHA384")
  }

  /// A device whose clock is behind its certificate still serves it.
  func testServerWithNotBeforeLaterThanNowAcceptsClients() async throws {
    let fixture = try TLSCertificateFixture(notBefore: "20991231000000Z")
    let server = try serverEngine(fixture)
    let (version, _, _) = try await handshake(
      client: { try RawOpenSSLClient(maxVersion: TLS1_3_VERSION, cipherList: nil) },
      server: server
    )
    XCTAssertEqual(version, TLS1_3_VERSION)
  }
}

private let fixturePreSharedKey = Data(repeating: 0xCD, count: 32)

private struct FixturePSKProvider: OcaPreSharedKeyProvider {
  func withPreSharedKey<T>(
    forIdentity identity: String,
    _ body: (UnsafeBufferPointer<UInt8>) throws -> T
  ) rethrows -> T? {
    guard identity == OcaPreSharedKeyIdentityHint else { return nil }
    return try fixturePreSharedKey.withUnsafeBytes { raw in
      try body(raw.bindMemory(to: UInt8.self))
    }
  }
}

/// TLS 1.2 PSK client callback: identity `OCA-PSK`, key `fixturePreSharedKey`.
private let rawClientPSKCallback: @convention(c) (
  OpaquePointer?,
  UnsafePointer<CChar>?,
  UnsafeMutablePointer<CChar>?,
  CUnsignedInt,
  UnsafeMutablePointer<UInt8>?,
  CUnsignedInt
) -> CUnsignedInt = { _, _, identity, maxIdentityLength, psk, maxPSKLength in
  let identityBytes = Array(OcaPreSharedKeyIdentityHint.utf8CString)
  guard let identity, let psk,
        identityBytes.count <= Int(maxIdentityLength),
        fixturePreSharedKey.count <= Int(maxPSKLength)
  else { return 0 }
  identity.update(from: identityBytes, count: identityBytes.count)
  fixturePreSharedKey.copyBytes(to: psk, count: fixturePreSharedKey.count)
  return CUnsignedInt(fixturePreSharedKey.count)
}

/// Bare OpenSSL client over memory BIOs. Does not verify the server.
private final class RawOpenSSLClient {
  private let ctx: OpaquePointer
  private let ssl: OpaquePointer
  private let rbio: OpaquePointer
  private let wbio: OpaquePointer

  /// `cipherList` limits TLS 1.2; a PSK client offers `OCA-PSK`.
  init(maxVersion: CInt, cipherList: String?, preSharedKey: Bool = false) throws {
    guard let ctx = SSL_CTX_new(TLS_client_method()) else { throw Ocp1Error.notConnected }
    self.ctx = ctx
    _ = COpenSSL_SSL_CTX_set_max_proto_version(ctx, maxVersion)
    if let cipherList {
      _ = SSL_CTX_set_cipher_list(ctx, cipherList)
    }
    if preSharedKey {
      SSL_CTX_set_psk_client_callback(ctx, rawClientPSKCallback)
    }
    SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, nil)
    guard let ssl = SSL_new(ctx), let rbio = BIO_new(BIO_s_mem()), let wbio = BIO_new(BIO_s_mem())
    else { throw Ocp1Error.notConnected }
    self.ssl = ssl
    self.rbio = rbio
    self.wbio = wbio
    SSL_set_bio(ssl, rbio, wbio)
    SSL_set_connect_state(ssl)
  }

  deinit {
    SSL_free(ssl)
    SSL_CTX_free(ctx)
  }

  var protocolVersion: CInt { SSL_version(ssl) }

  /// Size of the server's ephemeral (EC)DH key, or 0 when there is none.
  var peerTemporaryKeyBits: CInt {
    var key: OpaquePointer?
    guard SSL_ctrl(ssl, SSL_CTRL_GET_PEER_TMP_KEY, 0, &key) == 1, let key else { return 0 }
    defer { EVP_PKEY_free(key) }
    return EVP_PKEY_get_bits(key)
  }

  var cipherName: String {
    String(cString: SSL_CIPHER_get_name(SSL_get_current_cipher(ssl)))
  }

  func handshake(over stream: PipeByteStream) async throws {
    while true {
      let ret = SSL_do_handshake(ssl)
      let err = ret == 1 ? 0 : SSL_get_error(ssl, ret)
      try await flush(to: stream)
      if ret == 1 { return }
      guard err == SSL_ERROR_WANT_READ else {
        throw Ocp1Error.status(.processingFailed)
      }
      let chunk = try await stream.read(count: 16 * 1024, awaitingAllRead: false)
      guard !chunk.isEmpty else { throw Ocp1Error.notConnected }
      _ = chunk.withUnsafeBytes { BIO_write(rbio, $0.baseAddress, CInt($0.count)) }
    }
  }

  private func flush(to stream: PipeByteStream) async throws {
    while COpenSSL_BIO_pending(wbio) > 0 {
      var buffer = [UInt8](repeating: 0, count: 16 * 1024)
      let count = BIO_read(wbio, &buffer, CInt(buffer.count))
      guard count > 0 else { return }
      try await stream.write(Data(buffer.prefix(Int(count))))
    }
  }
}

#endif
#endif
