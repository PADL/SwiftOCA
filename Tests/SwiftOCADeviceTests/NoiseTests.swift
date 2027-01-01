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

#if os(Linux)
#if canImport(COpenSSL) && canImport(IORing)

import Foundation
import Glibc
@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
@testable import SwiftOCASecure
@testable import SwiftOCASecureDevice
@preconcurrency import XCTest

private func hex(_ string: String) -> [UInt8] {
  try! [UInt8](hexString: string)
}

private func secret(_ bytes: [UInt8]) throws -> Ocp1NoiseSecret {
  try bytes.withUnsafeBytes { try Ocp1NoiseSecret(copying: $0) }
}

private let key = Data((0..<32).map { UInt8($0) })
private let otherKey = Data(repeating: 0x42, count: 32)
private let identity = "00112233445566778899aabbccddeeff"
private let otherIdentity = "ffeeddccbbaa99887766554433221100"

private func makeEngines(
  serverKeys: [String: Data]
) async throws -> (Ocp1NoiseEngine, Ocp1NoiseEngine) {
  let manager = try await securityManager(keys: serverKeys)
  return try (
    Ocp1NoiseEngine(role: .initiator(.preSharedKey(identity: identity, key: key))),
    Ocp1NoiseEngine(role: .responder(
      identities: manager.preSharedKeyIdentities,
      provider: manager
    ))
  )
}

@OcaDevice
private func securityManager(
  keys: [String: Data]
) async throws -> SwiftOCADevice.OcaSecurityManager {
  let device = OcaDevice()
  try await device.initializeDefaultObjects()
  let manager = await device.securityManager!
  for (identity, key) in keys {
    try manager.loadPreSharedKey(identity: identity, key: key)
  }
  return manager
}

private func handshake(_ engine: Ocp1NoiseEngine, _ stream: PipeByteStream) async throws {
  try await engine.handshake(
    read: { try await stream.read(count: $0, awaitingAllRead: false) },
    write: { try await stream.write($0) }
  )
}

/// Shakes hands over a new pipe.
private func connect(
  _ client: Ocp1NoiseEngine, _ server: Ocp1NoiseEngine
) async throws -> (PipeByteStream, PipeByteStream) {
  let (a, b) = PipeByteStream.makePair()
  async let serverDone: () = handshake(server, b)
  try await handshake(client, a)
  try await serverDone
  return (a, b)
}

private func write(
  _ engine: Ocp1NoiseEngine, _ stream: PipeByteStream, _ data: Data
) async throws {
  _ = try await engine.write(
    data,
    read: { try await stream.read(count: $0, awaitingAllRead: false) },
    write: { try await stream.write($0) }
  )
}

private func read(
  _ engine: Ocp1NoiseEngine, _ stream: PipeByteStream, _ count: Int, chunk: Int = .max
) async throws -> Data {
  try await engine.read(
    count,
    awaitingAllRead: true,
    read: { try await stream.read(count: min($0, chunk), awaitingAllRead: false) },
    write: { try await stream.write($0) }
  )
}

final class NoiseTests: XCTestCase {
  // MARK: - Handshake

  /// The cacophony project's published vector for this protocol.
  func testPublishedVector() throws {
    let psk = try secret(hex("54686973206973206d7920417573747269616e20706572737065637469766521"))
    let prologue = Array("John Galt".utf8)
    var initiator = try Ocp1NoiseHandshake(
      preSharedKey: psk,
      prologue: prologue,
      ephemeralPrivateKey: secret(
        hex("893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a")
      )
    )
    var responder = try Ocp1NoiseHandshake(
      preSharedKey: psk,
      prologue: prologue,
      ephemeralPrivateKey: secret(
        hex("bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b")
      )
    )

    let initiation = try initiator.writeInitiation(payload: Array("Ludwig von Mises".utf8))
    XCTAssertEqual(initiation, hex(
      "ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c7944" +
        "79b962b8aff8485742ac32f905ba45369e2465fb59e138a93d67a0d1266b6a54"
    ))
    XCTAssertEqual(try responder.readInitiation(initiation), Array("Ludwig von Mises".utf8))

    let response = try responder.writeResponse(payload: Array("Murray Rothbard".utf8))
    XCTAssertEqual(response, hex(
      "95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f144808843" +
        "d6062704d5a9c422a8e834423f8c1feada7e8d0d910a1a2cd030fb584221e3"
    ))
    XCTAssertEqual(try initiator.readResponse(response), Array("Murray Rothbard".utf8))

    let hash = hex("f4d03dc34495c95729ea6de9e1b59004b59733102488b3e24bc441e0be208eaf")
    XCTAssertEqual(initiator.handshakeHash, hash)
    XCTAssertEqual(responder.handshakeHash, hash)

    let a = try initiator.split(isInitiator: true)
    let b = try responder.split(isInitiator: false)
    let transport: [(Ocp1NoiseCipher, Ocp1NoiseCipher, [UInt8], String)] = [
      (a.send, b.receive, Array("F. A. Hayek".utf8),
       "e632c3763d7669067383433197a3baddf146e9e70ad4b4e9e59e0f"),
      (b.send, a.receive, Array("Carl Menger".utf8),
       "64c6bee32ea91c8474bb4c21d7a700109ad45af77b29764ba5eb1e"),
      (a.send, b.receive, Array("Jean-Baptiste Say".utf8),
       "e2fa0bed0603b62d3ccac2ecabbf3fe33f3e86514909b323361626266cb2471cc8"),
      (b.send, a.receive, Array("Eugen B".utf8) + [0xF6] + Array("hm von Bawerk".utf8), // Latin-1
       "0c01dc9cec1fe4ddd692e8dd32188aa351088dc91183639a53b57aa4692b5ebdef8b8ca111"),
    ]
    for (sender, receiver, plaintext, ciphertext) in transport {
      let sealed = try sender.seal(plaintext)
      XCTAssertEqual(sealed, hex(ciphertext))
      XCTAssertEqual(try receiver.open(sealed[...]), plaintext)
    }
  }

  /// An initiation captured from the alpha of AES70 Explorer 2, under an all-zero PSK.
  func testExplorerInitiationIsAccepted() async throws {
    let engine = try await makeEngines(serverKeys: [identity: Data(count: 32)]).1
    let (a, b) = PipeByteStream.makePair()
    try await a.write(Data(hex(
      "00410100112233445566778899aabbccddeeffa8561d4a7d50163b6baa6d242bc5" +
        "6e926b64b8f39b99f3105b5d0560ba24265d742ea5acdc817c6c8f6da5c6df4df96b"
    )))
    try await handshake(engine, b)
    let response = try await a.read(count: 50, awaitingAllRead: true)
    XCTAssertEqual(Array(response.prefix(2)), [0, 48])
    let peer = await engine.peerIdentity()
    XCTAssertEqual(peer, .preSharedKey(identity: identity))
  }

  func testLowOrderEphemeralIsRefused() throws {
    let psk = try secret(Array(key))
    var initiator = try Ocp1NoiseHandshake(preSharedKey: psk)
    _ = try initiator.writeInitiation()
    XCTAssertThrowsError(try initiator.readResponse([UInt8](repeating: 0, count: 48))) {
      XCTAssertEqual($0 as? Ocp1NoiseError, .cryptoFailure)
    }
  }

  // MARK: - Engine

  /// The identifier picks the key, whatever its case, from others Noise can't use; a write larger
  /// than a Noise message is split and rejoined, in both directions.
  func testEngineRoundTripAndKeySelection() async throws {
    let (client, server) = try await makeEngines(serverKeys: [
      "OCA-PSK": otherKey, otherIdentity: otherKey, identity.uppercased(): key,
    ])
    let (a, b) = try await connect(client, server)
    let peer = await server.peerIdentity()
    XCTAssertEqual(peer, .preSharedKey(identity: identity.uppercased()))

    let large = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    try await write(client, a, large)
    let first = try await read(server, b, 10, chunk: 1000)
    let rest = try await read(server, b, large.count - 10, chunk: 1000)
    XCTAssertEqual(first + rest, large)

    try await write(server, b, Data("reply".utf8))
    let reply = try await read(client, a, 5, chunk: 1)
    XCTAssertEqual(reply, Data("reply".utf8))
  }

  func testEngineRefusesWrongKeyAndUnknownIdentifier() async throws {
    for (keys, expected): ([String: Data], Ocp1NoiseError) in [
      ([identity: otherKey], .authenticationFailed),
      ([otherIdentity: key, "OCA-PSK": key], .unknownKeyIdentifier),
      ([identity: Data(repeating: 1, count: 16)], .unknownKeyIdentifier),
    ] {
      try await assertRefused(serverKeys: keys, expected)
    }
  }

  private func assertRefused(
    serverKeys: [String: Data], _ expected: Ocp1NoiseError
  ) async throws {
    let (client, server) = try await makeEngines(serverKeys: serverKeys)
    let (a, b) = PipeByteStream.makePair()
    let clientTask = Task { try await handshake(client, a) }
    do {
      try await handshake(server, b)
      XCTFail("a handshake under another key should fail")
    } catch {
      XCTAssertEqual(error as? Ocp1NoiseError, expected)
    }
    let peer = await server.peerIdentity()
    XCTAssertEqual(peer, .anonymous)
    await b.close()
    let clientResult = await clientTask.result
    XCTAssertThrowsError(try clientResult.get())
  }

  /// A replayed record fails, its nonce having passed, and ends the session.
  func testReplayedRecordEndsSession() async throws {
    let (client, server) = try await makeEngines(serverKeys: [identity: key])
    let (a, b) = try await connect(client, server)

    _ = try await client.write(
      Data("once".utf8),
      read: { _ in Data() },
      write: { try await a.write($0 + $0) }
    )
    let once = try await read(server, b, 4)
    XCTAssertEqual(once, Data("once".utf8))
    do {
      _ = try await read(server, b, 4)
      XCTFail("a replayed record should fail")
    } catch {
      XCTAssertEqual(error as? Ocp1NoiseError, .authenticationFailed)
    }
    do {
      try await write(server, b, Data("more".utf8))
      XCTFail("the session should have ended")
    } catch {
      XCTAssertEqual(error as? Ocp1Error, .notConnected)
    }
  }

  /// A read left waiting by one session does not feed what it gets to the next.
  func testReadPendingAcrossResetIsDiscarded() async throws {
    let (client, server) = try await makeEngines(serverKeys: [identity: key])
    let (a, b) = try await connect(client, server)

    let stale = Task { try await read(client, a, 1) }
    try await Task.sleep(for: .milliseconds(50))
    await client.reset()
    await server.reset()
    let (c, d) = try await connect(client, server)
    try await b.write(Data([0, 1, 2]))
    let staleResult = await stale.result
    XCTAssertThrowsError(try staleResult.get()) {
      XCTAssertEqual($0 as? Ocp1Error, .notConnected)
    }

    try await write(server, d, Data("new".utf8))
    let fresh = try await read(client, c, 3)
    XCTAssertEqual(fresh, Data("new".utf8))
  }

  /// Closing during the handshake ends it, rather than leaving a session behind.
  func testShutdownDuringHandshakeEndsIt() async throws {
    let (client, _) = try await makeEngines(serverKeys: [:])
    let (a, b) = PipeByteStream.makePair()
    let pending = Task { try await handshake(client, a) }
    _ = try await b.read(count: 67, awaitingAllRead: true)
    try await client.shutdown(read: { _ in Data() }, write: { _ in })
    try await b.write(Data([0, 48]) + Data(count: 48))
    let result = await pending.result
    XCTAssertThrowsError(try result.get()) {
      XCTAssertEqual($0 as? Ocp1Error, .notConnected)
    }
  }

  func testCredentialsNoiseCannotUseAreRefused() {
    for credential: Ocp1TLSCredential in [
      .preSharedKey(identity: identity, key: Data(repeating: 1, count: 16)),
      .preSharedKey(identity: "OCA-PSK", key: key),
      .certificateFile(certPath: "/nonexistent", keyPath: "/nonexistent"),
    ] {
      XCTAssertThrowsError(try Ocp1NoiseEngine(role: .initiator(credential)))
    }
  }

  // MARK: - Connection and endpoint

  private func loopback() -> sockaddr_in {
    var sin = sockaddr_in()
    sin.sin_family = sa_family_t(AF_INET)
    sin.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
    return sin
  }

  func testConnectionRoundTripAndReconnect() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    try await device.securityManager.loadPreSharedKey(identity: identity, key: key)
    let endpoint = try await Ocp1OpenSSLStreamDeviceEndpoint(
      address: loopback(), securityProtocol: .noise, device: device
    )
    #if canImport(dnssd)
    XCTAssertEqual(endpoint.advertisedServices.map(\.serviceType.rawValue), ["_ocanoise._tcp."])
    #endif
    let port = endpoint.port
    let task = Task { try await endpoint.run() }
    try await Task.sleep(for: .milliseconds(100))

    let connection = try await Ocp1NoiseConnection(
      host: "127.0.0.1",
      port: port,
      credential: .preSharedKey(identity: identity, key: key)
    )
    for _ in 0..<2 {
      try await connection.connect()
      let members = try await connection.rootBlock.resolveActionObjects()
      XCTAssertFalse(members.isEmpty)
      let controller = await endpoint.controllers.last
      XCTAssertEqual(controller?.peerIdentity, .preSharedKey(identity: identity))
      XCTAssertEqual(controller?.flags.contains(.hasTransportLayerSecurity), true)
      try await connection.disconnect()
    }

    let stranger = try await Ocp1NoiseConnection(
      host: "127.0.0.1",
      port: port,
      credential: .preSharedKey(identity: identity, key: otherKey),
      options: OcaConnectionOptions(flags: [])
    )
    do {
      try await stranger.connect()
      XCTFail("a connection under another key should fail")
    } catch {}

    task.cancel()
    _ = try? await task.value
  }

  func testEndpointRefusesCertificateWithNoise() async throws {
    do {
      _ = try await Ocp1OpenSSLStreamDeviceEndpoint(
        address: loopback(),
        securityProtocol: .noise,
        clientCertificateTrustRoots: .caFile("/nonexistent"),
        device: OcaDevice()
      )
      XCTFail("trust roots mean nothing to Noise")
    } catch {
      XCTAssertEqual(error as? Ocp1Error, .status(.parameterError))
    }
  }
}

#endif
#endif
