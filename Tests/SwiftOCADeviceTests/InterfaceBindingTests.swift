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

#if os(Linux) && NonEmbeddedBuild

import FlyingSocks
import Foundation
import Glibc
@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
#if canImport(COpenSSL) && canImport(IORing)
import SwiftOCASecure
import SwiftOCASecureDevice
#endif
import SystemPackage
@preconcurrency import XCTest

// Endpoints bound to an interface listen on the wildcard address, as a daemon serving one
// interface does. A connection from the host itself to 127.0.0.1 arrives on the loopback
// interface, so an endpoint bound to `lo` accepts it and one bound to any other refuses it.

private func wildcardAddress(port: UInt16) -> Data {
  var addr = sockaddr_in()
  addr.sin_family = sa_family_t(AF_INET)
  addr.sin_port = port.bigEndian
  addr.sin_addr.s_addr = INADDR_ANY
  return withUnsafeBytes(of: addr) { Data($0) }
}

/// A port no one is listening on, for endpoints that bind only once they run.
private func unusedPort(type: FlyingSocks.SocketType = .stream) throws -> UInt16 {
  let socket = try FlyingSocks.Socket(domain: AF_INET, type: type)
  defer { try? socket.close() }
  try socket.bind(to: .inet(ip4: "127.0.0.1", port: 0))
  guard case let .ip4(_, port) = try socket.sockname() else {
    throw SocketError.unsupportedAddress
  }
  return port
}

/// An interface other than loopback, if the host has one.
private func nonLoopbackInterface() throws -> String {
  guard let interfaces = if_nameindex() else { throw XCTSkip("no interfaces") }
  defer { if_freenameindex(interfaces) }
  var index = 0
  while interfaces[index].if_index != 0 {
    let name = String(cString: interfaces[index].if_name)
    if name != "lo" { return name }
    index += 1
  }
  throw XCTSkip("no interface other than loopback")
}

/// Connects to 127.0.0.1 on `port`, retrying while the endpoint has yet to listen.
private func connect(port: UInt16) async throws -> AsyncSocket {
  let deadline = ContinuousClock.now + .seconds(2)
  while true {
    do {
      return try await AsyncSocket.connected(to: .inet(ip4: "127.0.0.1", port: port))
    } catch where ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(25))
    }
  }
}

/// The errno a blocking connect to 127.0.0.1 on `port` fails with, or 0 if it succeeds.
private func connectErrno(port: UInt16) -> Int32 {
  let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
  guard fd >= 0 else { return errno }
  defer { close(fd) }
  var addr = sockaddr_in()
  addr.sin_family = sa_family_t(AF_INET)
  addr.sin_port = port.bigEndian
  addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
  let result = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
  }
  return result == 0 ? 0 : errno
}

#if canImport(IORing)
final class IORingInterfaceBindingTests: XCTestCase {
  private func makeStreamEndpoint(
    interfaceName: String
  ) async throws -> (OcaIORingStreamDeviceEndpoint, Task<(), Error>, UInt16) {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let port = try unusedPort()
    let endpoint = try await OcaIORingStreamDeviceEndpoint(
      address: wildcardAddress(port: port),
      interfaceName: interfaceName,
      device: device
    )
    return (endpoint, Task { try await endpoint.run() }, port)
  }

  func testStreamEndpointBoundToLoopbackAcceptsLoopbackConnections() async throws {
    let (endpoint, task, port) = try await makeStreamEndpoint(interfaceName: "lo")
    defer { task.cancel() }
    XCTAssertEqual(endpoint.interfaceName, "lo")
    let client = try await connect(port: port)
    defer { try? client.close() }
    let added = await waitUntil { await endpoint.controllers.count == 1 }
    XCTAssertTrue(added, "controller was not added")
  }

  func testStreamEndpointBoundToAnotherInterfaceRefusesLoopbackConnections() async throws {
    let interfaceName = try nonLoopbackInterface()
    let (endpoint, task, port) = try await makeStreamEndpoint(interfaceName: interfaceName)
    defer { task.cancel() }
    let listening = await waitUntil { await endpoint.socket != nil }
    XCTAssertTrue(listening, "endpoint did not listen")
    XCTAssertEqual(connectErrno(port: port), ECONNREFUSED)
  }

  func testStreamEndpointFailsWithoutTheInterface() async throws {
    let (_, task, _) = try await makeStreamEndpoint(interfaceName: "nosuchif0")
    do {
      try await task.value
      XCTFail("an endpoint bound to a missing interface ran")
    } catch {
      XCTAssertEqual(error as? Errno, Errno(rawValue: ENODEV))
    }
  }

  func testDatagramEndpointSocketIsBoundToTheInterface() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let endpoint = try await OcaIORingDatagramDeviceEndpoint(
      address: wildcardAddress(port: unusedPort(type: .datagram)),
      interfaceName: "lo",
      device: device
    )
    let task = Task { try await endpoint.run() }
    defer { task.cancel() }
    let listening = await waitUntil { await endpoint.socket != nil }
    XCTAssertTrue(listening, "endpoint did not bind")
    let boundSocket = await endpoint.socket
    let socket = try XCTUnwrap(boundSocket)
    // IFNAMSIZ bytes, as getsockopt(SO_BINDTODEVICE) refuses a shorter buffer
    var name: (UInt64, UInt64) = (0, 0)
    try withUnsafePointer(to: &name) {
      try socket.getOpaqueOption(option: SO_BINDTODEVICE, value: $0)
    }
    let bytes = withUnsafeBytes(of: name) { Array($0.prefix { $0 != 0 }) }
    XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "lo")
  }

  func testStreamEndpointRefusesAnEmptyOrOverlongInterfaceName() async throws {
    for name in ["", String(repeating: "x", count: Int(IFNAMSIZ))] {
      let (_, task, _) = try await makeStreamEndpoint(interfaceName: name)
      do {
        try await task.value
        XCTFail("an endpoint bound to \"\(name)\" ran")
      } catch {
        XCTAssertEqual(error as? Errno, .invalidArgument, name)
      }
    }
  }

  func testDatagramEndpointFailsWithoutTheInterface() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let endpoint = try await OcaIORingDatagramDeviceEndpoint(
      address: wildcardAddress(port: unusedPort(type: .datagram)),
      interfaceName: "nosuchif0",
      device: device
    )
    do {
      try await endpoint.run()
      XCTFail("an endpoint bound to a missing interface ran")
    } catch {
      XCTAssertEqual(error as? Errno, Errno(rawValue: ENODEV))
    }
  }
}
#endif

#if canImport(COpenSSL) && canImport(IORing)
/// The OpenSSL endpoints bind their socket when they are initialized, so a missing interface
/// fails initialization rather than running.
final class OpenSSLInterfaceBindingTests: XCTestCase {
  private static let testIdentity = OcaPreSharedKeyIdentityHint
  private static let testKey = Data(repeating: 0x42, count: 32)

  private func makeDevice() async throws -> OcaDevice {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    try await device.securityManager.loadPreSharedKey(
      identity: Self.testIdentity,
      key: Self.testKey
    )
    return device
  }

  private func wildcardSocketAddress() -> sockaddr_in {
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = INADDR_ANY
    return addr
  }

  private func makeStreamEndpoint(
    interfaceName: String
  ) async throws -> Ocp1OpenSSLStreamDeviceEndpoint {
    try await Ocp1OpenSSLStreamDeviceEndpoint(
      address: wildcardSocketAddress(),
      interfaceName: interfaceName,
      device: makeDevice()
    )
  }

  private func makeDatagramEndpoint(
    interfaceName: String
  ) async throws -> Ocp1OpenSSLDTLSDeviceEndpoint {
    try await Ocp1OpenSSLDTLSDeviceEndpoint(
      address: wildcardSocketAddress(),
      interfaceName: interfaceName,
      device: makeDevice()
    )
  }

  /// The interface the endpoint's socket is bound to, read with SO_BINDTODEVICE.
  private func boundInterface(_ endpoint: OcaIORingDeviceEndpoint) async throws -> String {
    let boundSocket = await endpoint.socket
    let socket = try XCTUnwrap(boundSocket)
    // IFNAMSIZ bytes, as getsockopt(SO_BINDTODEVICE) refuses a shorter buffer
    var name: (UInt64, UInt64) = (0, 0)
    try withUnsafePointer(to: &name) {
      try socket.getOpaqueOption(option: SO_BINDTODEVICE, value: $0)
    }
    let bytes = withUnsafeBytes(of: name) { Array($0.prefix { $0 != 0 }) }
    return String(decoding: bytes, as: UTF8.self)
  }

  func testStreamEndpointBoundToLoopbackAcceptsLoopbackConnections() async throws {
    let endpoint = try await makeStreamEndpoint(interfaceName: "lo")
    let task = Task { try await endpoint.run() }
    defer { task.cancel() }
    XCTAssertEqual(endpoint.interfaceName, "lo")
    XCTAssertTrue(endpoint.description.contains(" on lo"), endpoint.description)
    let bound = try await boundInterface(endpoint)
    XCTAssertEqual(bound, "lo")
    let connection = try await Ocp1OpenSSLConnection(
      host: "127.0.0.1",
      port: endpoint.port,
      credential: .preSharedKey(identity: Self.testIdentity, key: Self.testKey),
      options: OcaConnectionOptions(flags: .refreshDeviceTreeOnConnection)
    )
    try await connection.connect()
    let connected = await connection.isConnected
    XCTAssertTrue(connected, "TLS connection over loopback did not establish")
    try? await connection.disconnect()
  }

  func testStreamEndpointFailsWithoutTheInterface() async throws {
    do {
      _ = try await makeStreamEndpoint(interfaceName: "nosuchif0")
      XCTFail("an endpoint bound to a missing interface was initialized")
    } catch {
      XCTAssertEqual(error as? Errno, Errno(rawValue: ENODEV))
    }
  }

  func testStreamEndpointRefusesAnEmptyOrOverlongInterfaceName() async throws {
    for name in ["", String(repeating: "x", count: Int(IFNAMSIZ))] {
      do {
        _ = try await makeStreamEndpoint(interfaceName: name)
        XCTFail("an endpoint bound to \"\(name)\" was initialized")
      } catch {
        XCTAssertEqual(error as? Errno, .invalidArgument, name)
      }
    }
  }

  func testDatagramEndpointSocketIsBoundToTheInterface() async throws {
    let endpoint = try await makeDatagramEndpoint(interfaceName: "lo")
    XCTAssertEqual(endpoint.interfaceName, "lo")
    let bound = try await boundInterface(endpoint)
    XCTAssertEqual(bound, "lo")
  }

  func testDatagramEndpointFailsWithoutTheInterface() async throws {
    do {
      _ = try await makeDatagramEndpoint(interfaceName: "nosuchif0")
      XCTFail("an endpoint bound to a missing interface was initialized")
    } catch {
      XCTAssertEqual(error as? Errno, Errno(rawValue: ENODEV))
    }
  }
}
#endif

final class WebSocketInterfaceBindingTests: XCTestCase {
  private func makeEndpoint(interfaceName: String) async throws -> OcaFlyingFoxDeviceEndpoint {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    return try await OcaFlyingFoxDeviceEndpoint(
      address: wildcardAddress(port: 0),
      interfaceName: interfaceName,
      device: device
    )
  }

  private func get(port: UInt16) async throws -> String {
    let client = try await AsyncSocket.connected(to: .inet(ip4: "127.0.0.1", port: port))
    defer { try? client.close() }
    let request = "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    try await client.write(Data(request.utf8))
    return try await String(decoding: client.read(atMost: 64), as: UTF8.self)
  }

  func testEndpointBoundToLoopbackServesLoopbackConnections() async throws {
    let endpoint = try await makeEndpoint(interfaceName: "lo")
    let task = Task { try await endpoint.run() }
    defer { task.cancel() }
    try await endpoint.waitUntilListening()
    let listeningPort = await endpoint.listeningPort
    let port = try XCTUnwrap(listeningPort)
    let response = try await get(port: port)
    XCTAssertTrue(response.hasPrefix("HTTP/1.1 "), response)
  }

  func testEndpointBoundToAnotherInterfaceRefusesLoopbackConnections() async throws {
    let interfaceName = try nonLoopbackInterface()
    let endpoint = try await makeEndpoint(interfaceName: interfaceName)
    let task = Task { try await endpoint.run() }
    defer { task.cancel() }
    try await endpoint.waitUntilListening()
    let listeningPort = await endpoint.listeningPort
    let port = try XCTUnwrap(listeningPort)
    XCTAssertEqual(connectErrno(port: port), ECONNREFUSED)
  }

  func testEndpointRefusesAnEmptyInterfaceName() async throws {
    let endpoint = try await makeEndpoint(interfaceName: "")
    do {
      try await endpoint.run()
      XCTFail("an endpoint bound to an empty interface name ran")
    } catch {
      XCTAssertEqual(error as? Errno, .invalidArgument)
    }
  }

  func testEndpointFailsWithoutTheInterface() async throws {
    let endpoint = try await makeEndpoint(interfaceName: "nosuchif0")
    do {
      try await endpoint.run()
      XCTFail("an endpoint bound to a missing interface ran")
    } catch {
      XCTAssertEqual(error as? Errno, Errno(rawValue: ENODEV))
    }
  }
}

#endif
