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
#endif
@testable import SwiftOCA
import XCTest

/// Ocp1NetworkAddress(_: UnsafePointer<sockaddr>) reads the whole family-sized address that
/// the pointer refers to, not a `sockaddr`-sized copy of it.
final class NetworkAddressSockaddrTests: XCTestCase {
  private struct BadPresentationAddress: Error {}

  private func storage(ipv6 presentation: String, port: UInt16) throws -> sockaddr_storage {
    var storage = sockaddr_storage()
    try withUnsafeMutableBytes(of: &storage) { bytes in
      var sin6 = sockaddr_in6()
      #if canImport(Darwin)
      sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
      #endif
      sin6.sin6_family = sa_family_t(AF_INET6)
      sin6.sin6_port = port.bigEndian
      guard inet_pton(AF_INET6, presentation, &sin6.sin6_addr) == 1 else {
        throw BadPresentationAddress()
      }
      bytes.storeBytes(of: sin6, as: sockaddr_in6.self)
    }
    return storage
  }

  private func storage(ipv4 presentation: String, port: UInt16) throws -> sockaddr_storage {
    var storage = sockaddr_storage()
    try withUnsafeMutableBytes(of: &storage) { bytes in
      var sin = sockaddr_in()
      #if canImport(Darwin)
      sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      #endif
      sin.sin_family = sa_family_t(AF_INET)
      sin.sin_port = port.bigEndian
      guard inet_pton(AF_INET, presentation, &sin.sin_addr) == 1 else {
        throw BadPresentationAddress()
      }
      bytes.storeBytes(of: sin, as: sockaddr_in.self)
    }
    return storage
  }

  private func networkAddress(_ storage: sockaddr_storage) throws -> Ocp1NetworkAddress {
    try withUnsafeBytes(of: storage) { bytes in
      try Ocp1NetworkAddress(bytes.baseAddress!.assumingMemoryBound(to: sockaddr.self))
    }
  }

  func testIPv6AddressKeepsItsLow64Bits() throws {
    let address = try networkAddress(storage(ipv6: "2001:db8::1:2:3:4", port: 65000))
    XCTAssertEqual(address, Ocp1NetworkAddress(address: "2001:db8::1:2:3:4", port: 65000))
  }

  func testIPv6LinkLocalAddressKeepsItsInterfaceIdentifier() throws {
    let address = try networkAddress(storage(ipv6: "fe80::200:5eff:fe00:5301", port: 65000))
    XCTAssertEqual(address, Ocp1NetworkAddress(address: "fe80::200:5eff:fe00:5301", port: 65000))
  }

  func testIPv4AddressIsUnchanged() throws {
    let address = try networkAddress(storage(ipv4: "192.0.2.1", port: 65000))
    XCTAssertEqual(address, Ocp1NetworkAddress(address: "192.0.2.1", port: 65000))
  }

  func testOtherFamiliesAreRefused() {
    var storage = sockaddr_storage()
    storage.ss_family = sa_family_t(AF_UNIX)
    XCTAssertThrowsError(try networkAddress(storage))
  }
}
#endif
