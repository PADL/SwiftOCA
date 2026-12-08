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

#if NonEmbeddedBuild
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#elseif canImport(WinSDK)
import WinSDK
#endif
import SocketAddress
@testable import SwiftOCA
import XCTest

/// Ocp1NetworkAddress(_: UnsafePointer<sockaddr>) reads the whole family-sized address that
/// the pointer refers to, not a `sockaddr`-sized copy of it.
final class NetworkAddressSockaddrTests: XCTestCase {
  /// 2001:db8::1:2:3:4
  private let documentationAddress: [UInt8] = [
    0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0x01, 0, 0x02, 0, 0x03, 0, 0x04,
  ]
  /// fe80::200:5eff:fe00:5301
  private let linkLocalAddress: [UInt8] = [
    0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0x02, 0, 0x5E, 0xFF, 0xFE, 0, 0x53, 0x01,
  ]

  private func ipv6(_ host: [UInt8], port: UInt16, scopeID: UInt32 = 0) -> [UInt8] {
    var sin6 = sockaddr_in6()
    #if canImport(Darwin)
    sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    #endif
    sin6.sin6_family = sa_family_t(AF_INET6)
    sin6.sin6_port = port.bigEndian
    sin6.sin6_scope_id = scopeID
    withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: host) }
    return withUnsafeBytes(of: sin6) { Array($0) }
  }

  private func ipv4(_ host: [UInt8], port: UInt16) -> [UInt8] {
    var sin = sockaddr_in()
    #if canImport(Darwin)
    sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    sin.sin_family = sa_family_t(AF_INET)
    sin.sin_port = port.bigEndian
    withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: host) }
    return withUnsafeBytes(of: sin) { Array($0) }
  }

  /// The address built from `bytes` held in a `sockaddr_storage`, as a socket API returns one.
  private func networkAddress(
    _ bytes: [UInt8],
    length: socklen_t? = nil
  ) throws -> Ocp1NetworkAddress {
    var storage = sockaddr_storage()
    withUnsafeMutableBytes(of: &storage) { $0.copyBytes(from: bytes) }
    return try withUnsafePointer(to: &storage) { pointer in
      try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        try Ocp1NetworkAddress($0, length: length)
      }
    }
  }

  /// The address built from `bytes` at offset 1 of a buffer, so misaligned for `sockaddr_in6`.
  private func unalignedNetworkAddress(_ bytes: [UInt8]) throws -> Ocp1NetworkAddress {
    let buffer = [0] + bytes
    return try buffer.withUnsafeBytes { raw in
      try Ocp1NetworkAddress(UnsafePointer<sockaddr>(OpaquePointer(raw.baseAddress! + 1)))
    }
  }

  func testIPv6AddressKeepsItsLow64Bits() throws {
    let address = try networkAddress(ipv6(documentationAddress, port: 65000))
    XCTAssertEqual(address, Ocp1NetworkAddress(address: "2001:db8::1:2:3:4", port: 65000))
  }

  func testIPv6LinkLocalAddressKeepsItsLow64Bits() throws {
    let address = try networkAddress(ipv6(linkLocalAddress, port: 65000))
    XCTAssertEqual(address, Ocp1NetworkAddress(address: "fe80::200:5eff:fe00:5301", port: 65000))
  }

  func testScopedLinkLocalAddressIsPresentedWithoutItsScope() throws {
    let address = try networkAddress(ipv6(linkLocalAddress, port: 65000, scopeID: 2))
    XCTAssertEqual(address, Ocp1NetworkAddress(address: "fe80::200:5eff:fe00:5301", port: 65000))
  }

  func testScopeEmbeddedInALinkLocalAddressIsDropped() throws {
    var embedded = linkLocalAddress
    embedded[3] = 2 // Darwin's getifaddrs (KAME) puts the scope in bytes 2-3
    let address = try networkAddress(ipv6(embedded, port: 65000, scopeID: 2))
    XCTAssertEqual(address, Ocp1NetworkAddress(address: "fe80::200:5eff:fe00:5301", port: 65000))
  }

  func testIPv6AddressAtAnUnalignedPointerIsRead() throws {
    let address = try unalignedNetworkAddress(ipv6(documentationAddress, port: 65000))
    XCTAssertEqual(address, Ocp1NetworkAddress(address: "2001:db8::1:2:3:4", port: 65000))
  }

  func testIPv4AddressIsUnchanged() throws {
    let address = try networkAddress(ipv4([192, 0, 2, 1], port: 65000))
    XCTAssertEqual(address, Ocp1NetworkAddress(address: "192.0.2.1", port: 65000))
  }

  func testAddressOfItsFamilysLengthIsAccepted() throws {
    let length = socklen_t(MemoryLayout<sockaddr_in6>.size)
    let address = try networkAddress(ipv6(documentationAddress, port: 65000), length: length)
    XCTAssertEqual(address, Ocp1NetworkAddress(address: "2001:db8::1:2:3:4", port: 65000))
  }

  func testIPv6AddressShorterThanItsFamilyIsRefused() {
    let length = socklen_t(MemoryLayout<sockaddr>.size)
    XCTAssertThrowsError(
      try networkAddress(ipv6(documentationAddress, port: 65000), length: length)
    ) { XCTAssertEqual($0 as? Ocp1Error, .invalidMessageSize) }
  }

  func testOtherFamiliesAreRefused() {
    var unix = sockaddr_storage()
    unix.ss_family = sa_family_t(AF_UNIX)
    let bytes = withUnsafeBytes(of: unix) { Array($0) }
    XCTAssertThrowsError(try networkAddress(bytes)) {
      XCTAssertEqual($0 as? Ocp1Error, .unknownServiceType)
    }
  }
}
#endif
