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

@_spi(SwiftOCAPrivate)
import SwiftOCA
import Logging
import SocketAddress

/// Advertises a service of the caller's DNS-SD type (not an OCA endpoint's) under the device's
/// name, registering it again whenever the device is renamed, until the task is cancelled.
///
/// A service whose listener is at `address`, bound to the interface `interfaceName` if given,
/// is announced where an endpoint at that address would be: on every interface for a wildcard
/// address, else on the interface holding the address or the one the socket is bound to, looked
/// up again at each registration; not at all for a loopback address. With no `address`, the
/// default, it is announced on every interface.
///
/// A registration that fails, because the DNS-SD responder is not running yet or is restarted
/// or no interface holds the address, say, is logged and retried under the device's latest
/// name, waiting `retryDelay`'s lower bound at first and twice as long each time after, up to
/// its upper bound. It never ends the caller's service: this returns only when cancelled. Without DNS-SD it waits to be cancelled.
@_spi(SwiftOCAPrivate)
@OcaDevice
public func advertiseDNSService(
  serviceType: String,
  address: (any SocketAddress)? = nil,
  interfaceName: String? = nil,
  port: UInt16,
  txtRecord: [(String, String)],
  deviceManager: OcaDeviceManager,
  logger: Logger,
  retryDelay: ClosedRange<Duration> = .seconds(1)...Duration.seconds(60)
) async {
  #if canImport(dnssd)
  await advertiseDNSService(
    serviceType: serviceType,
    address: address,
    interfaceName: interfaceName,
    port: port,
    deviceManager: deviceManager,
    logger: logger,
    retryDelay: retryDelay
  ) { txtRecord }
  #else
  let (cancellation, continuation) = AsyncStream<Never>.makeStream()
  await withTaskCancellationHandler {
    for await _ in cancellation {}
  } onCancel: {
    continuation.finish()
  }
  #endif
}

#if canImport(dnssd)
/// As above, with the TXT record asked for at each registration.
@OcaDevice
func advertiseDNSService(
  serviceType: String,
  address: (any SocketAddress)?,
  interfaceName: String?,
  port: UInt16,
  deviceManager: OcaDeviceManager,
  logger: Logger,
  retryDelay: ClosedRange<Duration>,
  txtRecord: @escaping @OcaDevice @Sendable () -> [(String, String)]
) async {
  var registrar: Task<(), Never>?
  var registeredName: String?
  do {
    for try await _ in deviceManager.$deviceName {
      // the latest name, which may have changed while the last was withdrawn
      guard deviceManager.deviceName != registeredName else { continue }
      registrar?.cancel()
      await registrar?.value
      let name = deviceManager.deviceName
      registeredName = name
      registrar = Task { @OcaDevice in
        if let address, OcaBonjourListenAddressClass(address) == .unreachable {
          logger.debug("not advertising \(serviceType) on port \(port): not reachable")
          return
        }
        await keepDNSServiceRegistered("\(serviceType) on port \(port)", logger: logger, retryDelay: retryDelay) {
          let scope = address.map {
            bonjourAdvertisingScope(for: $0, interfaceName: interfaceName)
          } ?? .anyInterface
          // no interface holds the address, or has the name, at present
          guard let interfaceIndex = scope.interfaceIndex else { throw DNSServiceError.badInterfaceIndex }
          return try await DNSServiceRegistration(
            interfaceIndex: interfaceIndex,
            name: name,
            regType: serviceType,
            port: port,
            txtRecord: txtRecord()
          )
        }
      }
    }
  } catch {
    // cancelled
  }
  // deregistered at once, so that the responder sends its goodbye while the process runs
  registrar?.cancel()
  await registrar?.value
}

/// Registers a service, and again whenever the registration fails, until the task is cancelled.
/// The wait before each attempt doubles from `retryDelay`'s lower
/// bound to its upper one, and starts again after a registration that lasted as long as that.
@OcaDevice
private func keepDNSServiceRegistered(
  _ service: String,
  logger: Logger,
  retryDelay: ClosedRange<Duration>,
  _ register: @OcaDevice () async throws -> DNSServiceRegistration
) async {
  var delay = retryDelay.lowerBound
  while !Task.isCancelled {
    let started = ContinuousClock.now
    do {
      let registration = try await register()
      var failure: DNSServiceError?
      for await error in registration.failure { failure = failure ?? error }
      await registration.deregister()
      guard !Task.isCancelled else { return }
      throw failure ?? .unknown
    } catch {
      guard !Task.isCancelled else { return }
      logger.warning("could not advertise \(service), retrying: \(error)")
    }
    if started.duration(to: .now) > retryDelay.upperBound { delay = retryDelay.lowerBound }
    try? await Task.sleep(for: delay)
    delay = min(delay * 2, retryDelay.upperBound)
  }
}
#endif
