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

import Glibc
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
import SwiftOCASecure
@testable import SwiftOCASecureDevice
@preconcurrency import XCTest

/// RFC 7469 pin-sha256 on the OpenSSL client: a controller without a
/// certificate of its own pins a self-signed P-384 device certificate.
final class OpenSSLPublicKeyPinTests: XCTestCase {
  private static let pskKey = Data(repeating: 0x5A, count: 32)

  private func serverEngine(_ fixture: TLSCertificateFixture) throws -> Ocp1OpenSSLEngine {
    try Ocp1OpenSSLEngine(
      mode: .server,
      credential: .certificatePEM(
        certificate: fixture.certificatePEM,
        privateKey: fixture.privateKeyPEM
      ),
      serverPSKProvider: PinTestPSKProvider(key: Self.pskKey)
    )
  }

  /// Handshake `client` against `server` over an in-memory pipe; returns
  /// the pin each side read from its peer.
  private func handshake(
    client: Ocp1OpenSSLEngine,
    server: Ocp1OpenSSLEngine
  ) async throws -> (client: Data?, server: Data?) {
    let (clientPipe, serverPipe) = PipeByteStream.makePair()
    async let clientPin: Data? = {
      try await client.handshake(
        read: { c in try await clientPipe.read(count: c, awaitingAllRead: false) },
        write: { d in try await clientPipe.write(d) }
      )
      return await client.peerPublicKeyPin()
    }()
    async let serverPin: Data? = {
      do {
        try await server.handshake(
          read: { c in try await serverPipe.read(count: c, awaitingAllRead: false) },
          write: { d in try await serverPipe.write(d) }
        )
      } catch {
        // a refusing client closes its end; let the client's error surface
        await serverPipe.close()
        throw error
      }
      return await server.peerPublicKeyPin()
    }()
    return try await (clientPin, serverPin)
  }

  private func pinningClient(
    _ pins: Set<Data>,
    hostname: String? = nil
  ) throws -> Ocp1OpenSSLEngine {
    try Ocp1OpenSSLEngine(
      mode: .client,
      credential: nil,
      verifyPeer: true,
      hostname: hostname,
      trustRoots: .publicKeyPins(pins)
    )
  }

  func testMatchingPinIsAccepted() async throws {
    let fixture = try TLSCertificateFixture()
    let other = try TLSCertificateFixture()
    let client = try pinningClient([other.publicKeyPin, fixture.publicKeyPin])
    let pins = try await handshake(client: client, server: serverEngine(fixture))
    XCTAssertEqual(pins.client, fixture.publicKeyPin)
    XCTAssertNil(pins.server, "a controller without a certificate presents none")
    let complete = await client.isHandshakeComplete
    XCTAssertTrue(complete)
  }

  func testMismatchedPinIsRefused() async throws {
    let fixture = try TLSCertificateFixture()
    let other = try TLSCertificateFixture()
    let client = try pinningClient([other.publicKeyPin])
    do {
      _ = try await handshake(client: client, server: serverEngine(fixture))
      XCTFail("a pin for another key must refuse the server")
    } catch {}
    let complete = await client.isHandshakeComplete
    XCTAssertFalse(complete)
    let pin = await client.peerPublicKeyPin()
    XCTAssertNil(pin)
  }

  func testEmptyPinSetRefusesEveryServer() async throws {
    let fixture = try TLSCertificateFixture()
    let client = try pinningClient([])
    do {
      _ = try await handshake(client: client, server: serverEngine(fixture))
      XCTFail("an empty pin set must refuse the server")
    } catch {}
    let complete = await client.isHandshakeComplete
    XCTAssertFalse(complete)
  }

  /// A device whose clock is 1970 mints a certificate valid from "now"
  /// (in its future to a controller, or the reverse) until 9999, self-signed.
  func testPinIsAcceptedDespiteHostnameValidityAndIssuer() async throws {
    let fixture = try TLSCertificateFixture(
      commonName: "ocp1-device",
      notBefore: "20991231000000Z",
      notAfter: "99991231235959Z"
    )
    let pinned = try pinningClient([fixture.publicKeyPin], hostname: "wrong.example")
    let pins = try await handshake(client: pinned, server: serverEngine(fixture))
    XCTAssertEqual(pins.client, fixture.publicKeyPin)

    // the same certificate fails chain validation: the pin is what admits it
    let anchored = try Ocp1OpenSSLEngine(
      mode: .client,
      credential: nil,
      verifyPeer: true,
      hostname: "wrong.example",
      trustRoots: .caData(fixture.certificatePEM)
    )
    do {
      _ = try await handshake(client: anchored, server: serverEngine(fixture))
      XCTFail("chain validation must refuse a wrong hostname and a future notBefore")
    } catch {}
  }

  func testCertificateClientConnectsWithDeviceCertificateAsAnchor() async throws {
    let fixture = try TLSCertificateFixture(commonName: "ocp1-device")
    let client = try Ocp1OpenSSLEngine(
      mode: .client,
      credential: nil,
      verifyPeer: true,
      hostname: "ocp1-device",
      trustRoots: .caData(fixture.certificatePEM)
    )
    let pins = try await handshake(client: client, server: serverEngine(fixture))
    XCTAssertEqual(pins.client, fixture.publicKeyPin)
  }

  func testPeerPublicKeyPinIsRecordedWithoutVerification() async throws {
    let fixture = try TLSCertificateFixture()
    let client = try Ocp1OpenSSLEngine(mode: .client, credential: nil, verifyPeer: false)
    let pins = try await handshake(client: client, server: serverEngine(fixture))
    XCTAssertEqual(pins.client, fixture.publicKeyPin)
    XCTAssertEqual(pins.client, TLSCertificateFixture.sha256(fixture.subjectPublicKeyInfo))
  }

  func testPSKHandshakeHasNoPeerPublicKeyPin() async throws {
    let fixture = try TLSCertificateFixture()
    let client = try Ocp1OpenSSLEngine(
      mode: .client,
      credential: .preSharedKey(identity: OcaPreSharedKeyIdentityHint, key: Self.pskKey)
    )
    let pins = try await handshake(client: client, server: serverEngine(fixture))
    XCTAssertNil(pins.client)
  }

  func testDeviceRefusesPublicKeyPinsForClientCertificates() throws {
    let pins = Ocp1TLSTrustRoots.publicKeyPins([Data(repeating: 0, count: 32)])
    XCTAssertThrowsError(
      try Ocp1OpenSSLEngine(mode: .server, credential: nil, clientTrustRoots: pins)
    )
    XCTAssertThrowsError(try Ocp1OpenSSLEngine.validateTrustRoots(pins))
  }

  func testSubjectPublicKeyInfoInCertificateMatchesOpenSSL() throws {
    let fixture = try TLSCertificateFixture()
    let spki = Ocp1TLSPublicKeyPin.subjectPublicKeyInfo(inCertificate: fixture.certificateDER)
    XCTAssertEqual(spki, fixture.subjectPublicKeyInfo)
  }

  func testMalformedCertificateHasNoSubjectPublicKeyInfo() throws {
    let fixture = try TLSCertificateFixture()
    let der = fixture.certificateDER
    let malformed: [Data] = [
      Data(),
      der.prefix(der.count / 2), // truncated
      fixture.subjectPublicKeyInfo, // a SEQUENCE, but not a Certificate
      Data([0x30, 0x84, 0xFF]), // length runs past the input
      Data([0x02, 0x01, 0x00]), // an INTEGER, not a SEQUENCE
    ]
    for input in malformed {
      XCTAssertNil(
        Ocp1TLSPublicKeyPin.subjectPublicKeyInfo(inCertificate: input),
        "\(Array(input.prefix(4)))"
      )
    }
  }

  // MARK: - Controller connection over the loopback

  /// Trust on first use: connect without verification, read the device's
  /// pin, then reconnect pinned. The device serves a certificate and a PSK.
  func testConnectionRecordsPinThenConnectsPinned() async throws {
    let fixture = try TLSCertificateFixture()
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    try await device.securityManager.loadPreSharedKey(
      identity: OcaPreSharedKeyIdentityHint,
      key: Self.pskKey
    )
    var loopback = sockaddr_in()
    loopback.sin_family = sa_family_t(AF_INET)
    loopback.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
    let endpoint = try await Ocp1OpenSSLStreamDeviceEndpoint(
      address: loopback,
      credential: .certificatePEM(
        certificate: fixture.certificatePEM,
        privateKey: fixture.privateKeyPEM
      ),
      device: device
    )
    let task = Task { try await endpoint.run() }
    defer { task.cancel() }
    try await Task.sleep(for: .milliseconds(100))

    let first = try await makePinTestConnection(
      port: endpoint.port,
      trustRoots: nil,
      flags: [.disableCertificateVerification]
    )
    try await first.connect()
    XCTAssertEqual(first.peerPublicKeyPin, fixture.publicKeyPin)
    try await first.disconnect()

    let pinned = try await makePinTestConnection(
      port: endpoint.port,
      trustRoots: .publicKeyPins([fixture.publicKeyPin]),
      flags: .refreshDeviceTreeOnConnection
    )
    try await pinned.connect()
    XCTAssertEqual(pinned.peerPublicKeyPin, fixture.publicKeyPin)
    let members = try await pinned.rootBlock.resolveActionObjects()
    XCTAssertFalse(members.isEmpty)
    try await pinned.disconnect()
  }
}

@OcaConnectionActor
private func makePinTestConnection(
  port: UInt16,
  trustRoots: Ocp1TLSTrustRoots?,
  flags: OcaConnectionFlags
) throws -> Ocp1OpenSSLConnection {
  try Ocp1OpenSSLConnection(
    host: "127.0.0.1",
    port: port,
    credential: nil,
    trustRoots: trustRoots,
    options: OcaConnectionOptions(flags: flags)
  )
}

private struct PinTestPSKProvider: OcaPreSharedKeyProvider {
  let key: Data

  func withPreSharedKey<T>(
    forIdentity identity: String,
    _ body: (UnsafeBufferPointer<UInt8>) throws -> T
  ) rethrows -> T? {
    guard identity == OcaPreSharedKeyIdentityHint else { return nil }
    return try key.withUnsafeBytes { raw in
      try body(raw.bindMemory(to: UInt8.self))
    }
  }
}

#endif
#endif
