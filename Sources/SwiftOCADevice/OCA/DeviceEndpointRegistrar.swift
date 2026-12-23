//
// Copyright (c) 2023-2025 PADL Software Pty Ltd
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

@_spi(SwiftOCAPrivate)
import SwiftOCA
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif
import Dispatch
import dnssd
import Logging
import SocketAddress

/// A helper class for advertising OCP.1 endpoints using Bonjour

public protocol OcaBonjourRegistrableDeviceEndpoint: OcaDeviceEndpoint {
  var serviceType: OcaNetworkAdvertisingServiceType { get }
  var port: UInt16 { get }
  /// Endpoint-specific TXT records (e.g. a WebSocket `path`), in registration order.
  var txtRecordAdditions: [(String, String)] { get }
  /// Every service advertised for this endpoint, each with its TXT records. Defaults to
  /// the one `serviceType`; an endpoint serving several control protocols lists one each.
  var advertisedServices: [(
    serviceType: OcaNetworkAdvertisingServiceType,
    txtRecordAdditions: [(String, String)]
  )] { get }
  /// The network interface the endpoint's socket is bound to, whose services are announced
  /// on that interface alone; nil, the default, for none.
  var interfaceName: String? { get }
}

public extension OcaBonjourRegistrableDeviceEndpoint {
  var txtRecordAdditions: [(String, String)] { [] }

  var interfaceName: String? {
    nil
  }

  var advertisedServices: [(
    serviceType: OcaNetworkAdvertisingServiceType,
    txtRecordAdditions: [(String, String)]
  )] {
    [(serviceType, txtRecordAdditions)]
  }
}

extension OcaDeviceManager {
  /// In registration order: AES70 requires the record to begin with `txtvers` and
  /// `protovers`, in that order. An endpoint's `additions` follow them, as AES70-4
  /// lists `path` after the two, then the device's own records.
  func txtRecords(adding additions: [(String, String)] = []) -> [(String, String)] {
    [("txtvers", "1"), ("protovers", "\(ocaVersion)")] + additions + [
      ("modelGUID", "\(modelGUID)"),
      ("serialNumber", "\(serialNumber)"),
    ]
  }
}

extension OcaBonjourRegistrableDeviceEndpoint {
  // Spawns the registrar without capturing `self` — backends that hold
  // the returned task strongly would otherwise form a retain cycle
  // (endpoint → task → self), preventing the deinit-based cancel from
  // ever firing and the mDNS goodbye from being sent on shutdown.
  // Reads the advertised services, port and address synchronously here so the
  // Task closure only captures the extracted values plus `device`.
  package func makeBonjourRegistrarTask(for device: OcaDevice) -> Task<(), Error> {
    let services = advertisedServices
    let port = port
    let listenAddress = address
    let interfaceName = interfaceName
    return Task {
      // one registration per service, all cancelled with the task
      try await withThrowingTaskGroup(of: Void.self) { group in
        for service in services {
          group.addTask {
            try await runBonjourEndpointRegistrar(
              serviceType: service.serviceType,
              address: listenAddress,
              interfaceName: interfaceName,
              port: port,
              txtRecordAdditions: service.txtRecordAdditions,
              for: device
            )
          }
        }
        try await group.waitForAll()
      }
    }
  }
}

@OcaDevice
package func runBonjourEndpointRegistrar(
  serviceType: OcaNetworkAdvertisingServiceType,
  address: (any SocketAddress)? = nil,
  interfaceName: String? = nil,
  port: UInt16,
  txtRecordAdditions: [(String, String)] = [],
  for device: OcaDevice
) async throws {
  let logger = await device.logger
  let deviceManager = await device.deviceManager!

  logger.trace("starting DNS endpoint registration task")
  await advertiseDNSService(
    serviceType: serviceType.rawValue,
    address: address,
    interfaceName: interfaceName,
    port: port,
    deviceManager: deviceManager,
    logger: logger,
    retryDelay: .seconds(1)...Duration.seconds(60)
  ) { deviceManager.txtRecords(adding: txtRecordAdditions) }
  logger.trace("ending DNS endpoint registration task")
  try Task.checkCancellation()
}

/// A service registered with DNS-SD for as long as the registration exists or until it
/// is deregistered, or until its connection to the responder fails, as it does when the
/// responder is restarted. The service type is the caller's, so this serves registrations
/// other than OCA's own.
@_spi(SwiftOCAPrivate)
public actor DNSServiceRegistration {
  private nonisolated(unsafe) let sdRef: DNSServiceRef
  /// Processes the responder's replies; once cancelled it deallocates `sdRef`.
  private nonisolated(unsafe) let source: DispatchSourceRead
  /// The source's queue, on which alone `sdRef` is used.
  private let queue: DispatchQueue
  /// Left once `sdRef` has been deallocated.
  private let deallocation = DispatchGroup()

  /// Yields the error that ended the registration, if one does, and then ends, as it does
  /// when the service is deregistered. For one reader.
  public nonisolated let failure: AsyncStream<DNSServiceError>

  /// Registers the service. A nil `name` is the host's name, a nil `domain` the default
  /// domains and a nil `host` this host. `txtRecord` is encoded by
  /// `DNSServiceTXTRecord.encode`, in the order given.
  public init(
    flags: UInt32 = 0,
    interfaceIndex: UInt32 = UInt32(kDNSServiceInterfaceIndexAny),
    name: String? = nil,
    regType: String,
    domain: String? = nil,
    host: String? = nil,
    port: UInt16, // in host byte order, unlike DNSServiceRegister() API
    txtRecord: [(String, String)] = []
  ) async throws {
    let (failure, continuation) = AsyncStream<DNSServiceError>.makeStream()
    let context = Unmanaged.passRetained(DNSServiceRegistrationContext(failure: continuation))

    let txtRecordBuffer = DNSServiceTXTRecord.encode(txtRecord)

    var sdRef: DNSServiceRef?

    let error = txtRecordBuffer.withUnsafeBufferPointer { txtRecordBufferPointer in
      DNSServiceRegister(
        &sdRef,
        flags,
        interfaceIndex,
        name,
        regType,
        domain,
        host,
        port.bigEndian,
        UInt16(txtRecordBufferPointer.count),
        txtRecordBufferPointer.baseAddress,
        DNSServiceRegisterBlock_Thunk,
        context.toOpaque()
      )
    }

    guard error == DNSServiceErrorType(kDNSServiceErr_NoError), let sdRef else {
      context.release()
      throw DNSServiceError(rawValue: error) ?? DNSServiceError.unknown
    }

    let queue = DispatchQueue(label: "com.padl.SwiftOCA.DNSServiceRegister")
    let source = DispatchSource.makeReadSource(fileDescriptor: DNSServiceRefSockFD(sdRef), queue: queue)
    self.sdRef = sdRef
    self.source = source
    self.queue = queue
    self.failure = failure

    let deallocation = deallocation
    deallocation.enter()
    nonisolated(unsafe) let unsafeSdRef = sdRef
    // cancelling the source, as deinit does at the latest, releases its handlers
    source.setEventHandler { [source] in
      let error = DNSServiceProcessResult(unsafeSdRef)
      if error != DNSServiceErrorType(kDNSServiceErr_NoError) {
        continuation.yield(DNSServiceError(rawValue: error) ?? .unknown)
      } else if !context.takeUnretainedValue().hasFailed {
        return
      }
      source.cancel()
    }
    source.setCancelHandler {
      DNSServiceRefDeallocate(unsafeSdRef)
      context.release()
      continuation.finish()
      deallocation.leave()
    }
    source.resume()
  }

  /// Replaces the TXT record of the registered service, which stays registered. Throws
  /// `DNSServiceError.badReference` once the service has been deregistered or has failed.
  public func update(txtRecord: [(String, String)]) throws {
    var txtRecordBuffer = DNSServiceTXTRecord.encode(txtRecord)
    // RFC 6763 section 6.1: a record with no entries is a single zero byte
    if txtRecordBuffer.isEmpty { txtRecordBuffer = [0] }

    let error = queue.sync {
      guard !source.isCancelled else { return DNSServiceErrorType(kDNSServiceErr_BadReference) }
      return txtRecordBuffer.withUnsafeBufferPointer { txtRecordBufferPointer in
        // a nil record is the service's primary TXT record; a zero TTL is the default one
        DNSServiceUpdateRecord(
          sdRef,
          nil,
          0,
          UInt16(txtRecordBufferPointer.count),
          txtRecordBufferPointer.baseAddress,
          0
        )
      }
    }

    guard error == DNSServiceErrorType(kDNSServiceErr_NoError) else {
      throw DNSServiceError(rawValue: error) ?? DNSServiceError.unknown
    }
  }

  /// Returns once the service has been withdrawn.
  public func deregister() async {
    source.cancel()
    await withCheckedContinuation { continuation in
      deallocation.notify(queue: queue) { continuation.resume() }
    }
  }

  deinit {
    source.cancel()
  }
}

/// What the callback of a registration needs, which outlives it until `sdRef` is deallocated.
private final class DNSServiceRegistrationContext: Sendable {
  let failure: AsyncStream<DNSServiceError>.Continuation
  /// Set by the callback, which the source's event handler calls, and read there after it.
  nonisolated(unsafe) var hasFailed = false

  init(failure: AsyncStream<DNSServiceError>.Continuation) {
    self.failure = failure
  }
}

@_cdecl("DNSServiceRegisterBlock_Thunk")
private func DNSServiceRegisterBlock_Thunk(
  _ sdRef: DNSServiceRef?,
  _ flags: DNSServiceFlags,
  _ error: DNSServiceErrorType,
  _ name: UnsafePointer<CChar>?,
  _ regType: UnsafePointer<CChar>?,
  _ domain: UnsafePointer<CChar>?,
  _ context: UnsafeMutableRawPointer?
) {
  guard let context, error != DNSServiceErrorType(kDNSServiceErr_NoError) else { return }
  let registration = Unmanaged<DNSServiceRegistrationContext>.fromOpaque(context).takeUnretainedValue()
  registration.hasFailed = true
  registration.failure.yield(DNSServiceError(rawValue: error) ?? .unknown)
}

public enum DNSServiceError: Int32, Error {
  case noError = 0
  case unknown = -65537
  case noSuchName = -65538
  case noMemory = -65539
  case badParam = -65540
  case badReference = -65541
  case badState = -65542
  case badFlags = -65543
  case unsupported = -65544
  case notInitialized = -65545
  case alreadyRegistered = -65547
  case nameConflict = -65548
  case invalid = -65549
  case firewall = -65550
  case incompatible = -65551
  case badInterfaceIndex = -65552
  case refused = -65553
  case noSuchRecord = -65554
  case noAuth = -65555
  case NoSuchKey = -65556
  case NATTraversal = -65557
  case noubleNAT = -65558
  case badTime = -65559
  case badSig = -65560
  case badKey = -65561
  case transient = -65562
  case serviceNotRunning = -65563
  case NATPortMappingUnsupported = -65564
  case NATPortMappingDisabled = -65565
  case noRouter = -65566
  case pollingMode = -65567
  case timeout = -65568
  case defunctConnection = -65569
  case policyDenied = -65570
  case notPermitted = -65571
}

#else

public protocol OcaBonjourRegistrableDeviceEndpoint: OcaDeviceEndpoint {}

#endif
