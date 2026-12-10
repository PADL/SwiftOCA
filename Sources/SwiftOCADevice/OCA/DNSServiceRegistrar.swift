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
/// up again at each registration; not at all for a loopback address, or if there is no such
/// interface then. With no `address`, the default, it is announced on every interface.
///
/// A registration that fails, because no DNS-SD responder is running yet say, is logged and
/// retried under the device's latest name, waiting `retryDelay`'s lower bound at first and
/// twice as long each time after, up to its upper bound. It never ends the caller's service:
/// this returns only when cancelled. Without DNS-SD it waits to be cancelled.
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
  var registration: DNSServiceRegistration?
  var registeredName: String?
  do {
    for try await _ in deviceManager.$deviceName {
      // renames made while a registration was retried have been registered already
      guard deviceManager.deviceName != registeredName else { continue }
      await registration?.deregister()
      registration = nil
      registeredName = nil
      var delay = retryDelay.lowerBound
      while registration == nil {
        try Task.checkCancellation()
        // the latest name, which may have changed since the registration began failing
        let name = deviceManager.deviceName
        let scope = address.map {
          bonjourAdvertisingScope(for: $0, interfaceName: interfaceName)
        } ?? .anyInterface
        guard let interfaceIndex = scope.interfaceIndex else {
          logger.debug("not advertising \(serviceType) on port \(port): not reachable")
          break
        }
        do {
          registration = try await DNSServiceRegistration(
            interfaceIndex: interfaceIndex,
            name: name,
            regType: serviceType,
            port: port,
            txtRecord: txtRecord
          )
          registeredName = name
        } catch {
          logger.warning("could not advertise \(serviceType) on port \(port), retrying: \(error)")
          try await Task.sleep(for: delay)
          delay = min(delay * 2, retryDelay.upperBound)
        }
      }
    }
  } catch {
    // cancelled
  }
  // deregistered at once, so that the responder sends its goodbye while the process runs
  await registration?.deregister()
  #else
  let (cancellation, continuation) = AsyncStream<Never>.makeStream()
  await withTaskCancellationHandler {
    for await _ in cancellation {}
  } onCancel: {
    continuation.finish()
  }
  #endif
}
