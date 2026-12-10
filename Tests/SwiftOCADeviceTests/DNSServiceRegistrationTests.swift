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

#if canImport(dnssd)

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@_spi(SwiftOCAPrivate) import SwiftOCA
@_spi(SwiftOCAPrivate) import SwiftOCADevice
import Logging
import SocketAddress
import XCTest

/// Exercises registration, browsing and resolution against whichever DNS-SD responder
/// the host runs, and is skipped where it runs none.
final class DNSServiceRegistrationTests: XCTestCase {
  private static let regType = "_swiftoca-test._tcp"

  /// The first value of `stream`, or nil if none arrives in time.
  private func first<T: Sendable>(
    for stream: AsyncStream<T>,
    within timeout: Duration = .seconds(5),
    where predicate: @escaping @Sendable (T) -> Bool = { _ in true }
  ) async -> T? {
    await withTaskGroup(of: T?.self) { group in
      group.addTask {
        for await value in stream where predicate(value) { return value }
        return nil
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return nil
      }
      let value = await group.next() ?? nil
      group.cancelAll()
      return value
    }
  }

  /// Every value of `stream` that arrives within `duration`.
  private func values<T: Sendable>(
    of stream: AsyncStream<T>,
    within duration: Duration,
    where predicate: @escaping @Sendable (T) -> Bool
  ) async -> [T] {
    let collector = Task {
      var values = [T]()
      for await value in stream where predicate(value) {
        values.append(value)
      }
      return values
    }
    try? await Task.sleep(for: duration)
    collector.cancel()
    return await collector.value
  }

  /// The name of an interface that is up, is not a loopback one and has an IPv4 address; nil
  /// if the host has none.
  private func multicastInterfaceName() -> String? {
    var ifaddrs: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddrs) == 0 else { return nil }
    defer { freeifaddrs(ifaddrs) }
    for ifa in sequence(first: ifaddrs, next: { $0?.pointee.ifa_next }) {
      guard let ifa, let address = ifa.pointee.ifa_addr,
            address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
      let flags = UInt32(ifa.pointee.ifa_flags)
      guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK) == 0,
            flags & UInt32(IFF_MULTICAST) != 0 else { continue }
      return String(cString: ifa.pointee.ifa_name)
    }
    return nil
  }

  private func listenerAddress(_ presentationAddress: String) throws -> any SocketAddress {
    try sockaddr_in(family: sa_family_t(AF_INET), presentationAddress: presentationAddress)
  }

  private func makeRegistrar(
    name: String,
    address: (any SocketAddress)?,
    interfaceName: String? = nil,
    port: UInt16
  ) async throws -> Task<(), Never> {
    let deviceManager = try await OcaDeviceManager(deviceDelegate: nil)
    await { @OcaDevice in deviceManager.deviceName = name }()
    return Task { @OcaDevice in
      await advertiseDNSService(
        serviceType: Self.regType,
        address: address,
        interfaceName: interfaceName,
        port: port,
        txtRecord: [("txtvers", "1")],
        deviceManager: deviceManager,
        logger: Logger(label: "test")
      )
    }
  }

  private func resolve(_ found: DNSServiceBrowseResult) async -> DNSServiceResolution? {
    await first(for: DNSServiceDiscovery.resolve(
      name: found.name,
      regType: found.regType,
      domain: found.domain
    ))
  }

  func testARegisteredServiceIsFoundAndItsTXTRecordCanBeReplaced() async throws {
    let name = "SwiftOCA test \(UInt32.random(in: 0...UInt32.max))"
    let registration: DNSServiceRegistration
    do {
      registration = try await DNSServiceRegistration(
        name: name,
        regType: Self.regType,
        port: 49152,
        txtRecord: [("txtvers", "1"), ("ver_slf", "0")]
      )
    } catch {
      throw XCTSkip("no DNS-SD responder to register with: \(error)")
    }

    let browse = try DNSServiceDiscovery.browse(regType: Self.regType)
    guard let found = await first(for: browse, where: { $0.isAdded && $0.name == name }) else {
      await registration.deregister()
      throw XCTSkip("the DNS-SD responder did not report the registered service")
    }

    let resolved = await resolve(found)
    XCTAssertEqual(resolved?.port, 49152)
    XCTAssertEqual(resolved?.txtRecords, ["txtvers": "1", "ver_slf": "0"])

    try await registration.update(txtRecord: [("txtvers", "1"), ("ver_slf", "1")])
    // the responder answers from its cache until the new record has been announced
    var updated: DNSServiceResolution?
    for _ in 0..<20 {
      updated = await resolve(found)
      if updated?.txtRecords["ver_slf"] == "1" { break }
      try await Task.sleep(for: .milliseconds(250))
    }
    XCTAssertEqual(updated?.txtRecords, ["txtvers": "1", "ver_slf": "1"])

    await registration.deregister()
    let removed = await first(for: browse, where: { !$0.isAdded && $0.name == name })
    XCTAssertNotNil(removed)

    do {
      try await registration.update(txtRecord: [])
      XCTFail("a deregistered service has no TXT record to replace")
    } catch {
      XCTAssertEqual(error as? DNSServiceError, .badReference)
    }
  }

  /// The last reference going deallocates the registration, which withdraws the service.
  func testADroppedRegistrationIsDeallocatedAndWithdrawn() async throws {
    let name = "SwiftOCA dropped \(UInt32.random(in: 0...UInt32.max))"
    let browse = try DNSServiceDiscovery.browse(regType: Self.regType)
    weak var dropped: DNSServiceRegistration?
    do {
      let registration: DNSServiceRegistration
      do {
        registration = try await DNSServiceRegistration(
          name: name,
          regType: Self.regType,
          port: 49154
        )
      } catch {
        throw XCTSkip("no DNS-SD responder to register with: \(error)")
      }
      dropped = registration
      guard await first(for: browse, where: { $0.isAdded && $0.name == name }) != nil else {
        throw XCTSkip("the DNS-SD responder did not report the registered service")
      }
    }
    XCTAssertNil(dropped)
    let removed = await first(for: browse, where: { !$0.isAdded && $0.name == name })
    XCTAssertNotNil(removed)
  }

  /// A service of the caller's type follows the device's name, and goes when cancelled.
  func testARegistrarFollowsTheDeviceName() async throws {
    let deviceManager = try await OcaDeviceManager(deviceDelegate: nil)
    let name = "SwiftOCA registrar \(UInt32.random(in: 0...UInt32.max))"
    await { @OcaDevice in deviceManager.deviceName = name }()
    let browse = try DNSServiceDiscovery.browse(regType: Self.regType)
    let registrar = Task { @OcaDevice in
      await advertiseDNSService(
        serviceType: Self.regType,
        port: 49153,
        txtRecord: [("txtvers", "1")],
        deviceManager: deviceManager,
        logger: Logger(label: "test")
      )
    }
    guard await first(for: browse, where: { $0.isAdded && $0.name == name }) != nil else {
      registrar.cancel()
      throw XCTSkip("no DNS-SD responder reported the registered service")
    }
    let renamed = name + " renamed"
    await { @OcaDevice in deviceManager.deviceName = renamed }()
    let found = await first(for: browse, where: { $0.isAdded && $0.name == renamed })
    XCTAssertNotNil(found)
    registrar.cancel()
    await registrar.value
    let removed = await first(for: browse, where: { !$0.isAdded && $0.name == renamed })
    XCTAssertNotNil(removed)
  }

  /// A service whose listener is bound to an interface is announced on that interface alone,
  /// as an endpoint bound to it is.
  func testARegistrarBoundToAnInterfaceIsFoundOnThatInterfaceAlone() async throws {
    guard let interfaceName = multicastInterfaceName() else {
      throw XCTSkip("no interface to announce a service on")
    }
    let name = "SwiftOCA bound \(UInt32.random(in: 0...UInt32.max))"
    let browse = try DNSServiceDiscovery.browse(regType: Self.regType)
    let registrar = try await makeRegistrar(
      name: name,
      address: listenerAddress("0.0.0.0:49155"),
      interfaceName: interfaceName,
      port: 49155
    )
    let found = await values(of: browse, within: .seconds(3)) { $0.isAdded && $0.name == name }
    registrar.cancel()
    await registrar.value
    guard !found.isEmpty else {
      throw XCTSkip("no DNS-SD responder reported the registered service")
    }
    XCTAssertEqual(Set(found.map(\.interfaceIndex)), [if_nametoindex(interfaceName)])
  }

  /// A service whose listener is at a loopback address is not announced, as such an endpoint's
  /// are not; one at the wildcard address, registered beside it, shows the responder answers.
  func testARegistrarForALoopbackListenerAnnouncesNothing() async throws {
    let suffix = UInt32.random(in: 0...UInt32.max)
    let loopbackName = "SwiftOCA loopback \(suffix)"
    let wildcardName = "SwiftOCA wildcard \(suffix)"
    let browse = try DNSServiceDiscovery.browse(regType: Self.regType)
    let loopback = try await makeRegistrar(
      name: loopbackName,
      address: listenerAddress("127.0.0.1:49156"),
      port: 49156
    )
    let wildcard = try await makeRegistrar(
      name: wildcardName,
      address: listenerAddress("0.0.0.0:49157"),
      port: 49157
    )
    let found = await values(of: browse, within: .seconds(3)) {
      $0.isAdded && ($0.name == loopbackName || $0.name == wildcardName)
    }
    loopback.cancel()
    wildcard.cancel()
    await loopback.value
    await wildcard.value
    guard found.contains(where: { $0.name == wildcardName }) else {
      throw XCTSkip("no DNS-SD responder reported the registered service")
    }
    XCTAssertFalse(found.contains { $0.name == loopbackName })
  }
}

#endif
