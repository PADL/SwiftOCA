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

import Foundation
import Glibc
@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
@preconcurrency import XCTest

private func wildcardAddress(port: UInt16) -> Data {
  var addr = sockaddr_in()
  addr.sin_family = sa_family_t(AF_INET)
  addr.sin_port = port.bigEndian
  addr.sin_addr.s_addr = INADDR_ANY
  return withUnsafeBytes(of: addr) { Data($0) }
}

final class WebSocketIPv6OnlyTests: XCTestCase {
  func testIPv4AndIPv6EndpointsShareAPort() async throws {
    let probe = socket(AF_INET6, Int32(SOCK_STREAM.rawValue), 0)
    guard probe >= 0 else { throw XCTSkip("no IPv6") }
    close(probe)
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let ipv4 = try await OcaFlyingFoxDeviceEndpoint(
      address: wildcardAddress(port: 0),
      device: device
    )
    let ipv4Task = Task { try await ipv4.run() }
    defer { ipv4Task.cancel() }
    try await ipv4.waitUntilListening()
    let listeningPort = await ipv4.listeningPort
    let port = try XCTUnwrap(listeningPort)

    var sin6 = sockaddr_in6()
    sin6.sin6_family = sa_family_t(AF_INET6)
    sin6.sin6_port = port.bigEndian
    let ipv6 = try await OcaFlyingFoxDeviceEndpoint(
      address: withUnsafeBytes(of: sin6) { Data($0) },
      device: device
    )
    let ipv6Task = Task { try await ipv6.run() }
    defer { ipv6Task.cancel() }
    // a dual-stack IPv6 listener would fail to bind beside the IPv4 one
    try await ipv6.waitUntilListening()
  }
}

#endif
