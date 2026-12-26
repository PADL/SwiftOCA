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

#if canImport(Darwin) || canImport(dnssd)

import Foundation
import Logging
@testable import SwiftOCA
import Synchronization
import Testing

private struct MockServiceInfo: OcaNetworkAdvertisingServiceInfo {
  let name: String

  var service: OcaNetworkAdvertisingService { .mDNS_DNSSD }
  var serviceType: OcaNetworkAdvertisingServiceType { .tcp }
  var domain: String { "local." }
  var hostname: String { "mock.local." }
  var port: UInt16 { 65000 }
  var addresses: [Data] { [] }
  var txtRecords: [String: String] { ["modelGUID": "0AE91B02010100", "serialNumber": "TEST01"] }

  func resolve() async throws {
    Issue.record("the broker resolved \(name) itself")
  }
}

/// Fails to resolve the first `failures` times it is asked.
private final class UnreliableServiceInfo: OcaNetworkAdvertisingServiceInfo {
  let name = "Unreliable"
  let failures: Int
  let attempts = Mutex(0)

  init(failures: Int) { self.failures = failures }

  var service: OcaNetworkAdvertisingService { .mDNS_DNSSD }
  var serviceType: OcaNetworkAdvertisingServiceType { .tcp }
  var domain: String { "local." }
  var hostname: String { "mock.local." }
  var port: UInt16 { 65000 }
  var addresses: [Data] { [] }
  var txtRecords: [String: String] { [:] }

  func resolve() async throws {
    let attempt = attempts.withLock { $0 += 1; return $0 }
    if attempt <= failures { throw Ocp1Error.serviceResolutionFailed }
  }

  static func == (lhs: UnreliableServiceInfo, rhs: UnreliableServiceInfo) -> Bool { lhs === rhs }
  func hash(into hasher: inout Hasher) { hasher.combine(name) }
}

private extension OcaNetworkAdvertisingServiceBrowserResult {
  var text: String {
    switch self {
    case let .added(info): "added \(info.name)"
    case let .removed(info): "removed \(info.name)"
    }
  }
}

private final class RecordedMessages: Sendable {
  private let messages = Mutex([String]())

  var all: [String] { messages.withLock { $0 } }

  func append(_ message: String) { messages.withLock { $0.append(message) } }
}

private struct RecordingLogHandler: LogHandler {
  let recorded: RecordedMessages
  var metadata = Logger.Metadata()
  var logLevel = Logger.Level.trace

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(
    level: Logger.Level,
    message: Logger.Message,
    metadata: Logger.Metadata?,
    source: String,
    file: String,
    function: String,
    line: UInt
  ) {
    recorded.append("\(level) \(message)")
  }
}

@Suite
struct ConnectionBrokerBrowsingTests {
  private typealias Result = OcaNetworkAdvertisingServiceBrowserResult

  /// Feeds `results` through the broker's dispatch and returns what `body` handled, in
  /// the order it finished handling it.
  private func handled(
    _ results: [Result],
    _ body: @escaping @Sendable (Result) async -> ()
  ) async -> [String] {
    let (stream, continuation) = AsyncStream<Result>.makeStream()
    for result in results { continuation.yield(result) }

    let (finished, finishedContinuation) = AsyncStream<String>.makeStream()
    let browsing = Task {
      await OcaConnectionBroker._forEachBrowseResult(in: stream) { result in
        await body(result)
        finishedContinuation.yield(result.text)
      }
    }
    // once all have been handled, as what is left when the results end is cancelled
    defer { browsing.cancel() }

    var order = [String]()
    for await text in finished {
      order.append(text)
      if order.count == results.count { break }
    }
    return order
  }

  /// The first service does not resolve until the second has been handled, which would
  /// never happen were they handled one after the other.
  @Test(.timeLimit(.minutes(1)))
  func aSlowServiceDoesNotHoldUpTheOthers() async {
    let (gate, gateContinuation) = AsyncStream<()>.makeStream()

    let order = await handled([
      .added(MockServiceInfo(name: "Slow")),
      .added(MockServiceInfo(name: "Quick")),
    ]) { result in
      if result.info.name == "Slow" {
        for await _ in gate { break }
      } else {
        gateContinuation.yield()
      }
    }

    // either can be the first to say that it has finished, once the gate is open
    #expect(Set(order) == ["added Quick", "added Slow"])
  }

  @Test(.timeLimit(.minutes(1)))
  func theResultsForOneServiceKeepTheirOrder() async {
    let service = MockServiceInfo(name: "Device")

    let order = await handled([.added(service), .removed(service), .added(service)]) { result in
      // the first to arrive takes the longest
      if case .added = result { try? await Task.sleep(for: .milliseconds(20)) }
    }

    #expect(order == ["added Device", "removed Device", "added Device"])
  }

  @Test(.timeLimit(.minutes(1)))
  func aServiceThatDoesNotResolveIsTriedAgain() async {
    let service = UnreliableServiceInfo(failures: 3)
    #expect(await OcaConnectionBroker._resolve(service, options: .init(reconnectPauseInterval: .milliseconds(1))))
    #expect(service.attempts.withLock { $0 } == 4)
  }

  @Test(.timeLimit(.minutes(1)))
  func aServiceThatResolvesOnceCancelledIsNotAdded() async {
    let service = UnreliableServiceInfo(failures: 0)
    let resolving = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return await OcaConnectionBroker._resolve(service, options: .init())
    }
    #expect(await resolving.value == false)
  }

  /// Nor does it keep its removal waiting, even if it was reported twice.
  @Test(.timeLimit(.minutes(1)))
  func aServiceIsNotTriedAgainOnceRemoved() async {
    let service = UnreliableServiceInfo(failures: .max)
    let resolved = Mutex([Bool]())

    let results = [Result.added(service), .added(service), .removed(service)]
    let order = await handled(results) { result in
      guard case .added = result else { return }
      let isResolved = await OcaConnectionBroker._resolve(service, options: .init(reconnectPauseInterval: .seconds(3600)))
      resolved.withLock { $0.append(isResolved) }
    }

    #expect(order == ["added Unreliable", "added Unreliable", "removed Unreliable"])
    #expect(resolved.withLock { $0 } == [false, false])
  }

  /// Whether it is told to stop or its results come to an end.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func servicesAreNotTriedAgainOnceBrowsingStops(isCancelled: Bool) async {
    let service = UnreliableServiceInfo(failures: .max)
    let (stream, continuation) = AsyncStream<Result>.makeStream()
    let (finished, finishedContinuation) = AsyncStream<Bool>.makeStream()
    continuation.yield(.added(service))

    let browsing = Task {
      await OcaConnectionBroker._forEachBrowseResult(in: stream) { _ in
        await finishedContinuation
          .yield(OcaConnectionBroker._resolve(service, options: .init(reconnectPauseInterval: .seconds(3600))))
      }
    }
    #expect(await waitUntil { service.attempts.withLock { $0 } > 0 })
    if isCancelled { browsing.cancel() } else { continuation.finish() }

    #expect(await finished.first { _ in true } == false)
  }

  /// A service is resolved before the broker is asked to add it, as the broker would
  /// otherwise be kept alive for as long as a service took to answer.
  @Test
  func theBrokerDoesNotResolveAServiceItself() async throws {
    let broker = await OcaConnectionBroker(serviceTypes: [])
    try await broker._onBrowseResult(.added(MockServiceInfo(name: "Device")))

    let device = try OcaConnectionBroker.DeviceIdentifier(
      serviceType: .tcp,
      modelGUID: OcaModelGUID("0AE91B02010100"),
      serialNumber: "TEST01",
      name: "Device"
    )
    #expect(try await broker.serviceInfo(for: device).name == "Device")
  }

  #if !canImport(Darwin)
  /// With no service type to browse for, as with no responder to ask, a dns_sd browser
  /// cannot start. This trapped; now it is logged, and tried again on a refresh.
  @Test
  func aBrowserThatCannotStartIsLoggedAndTriedAgain() async {
    let recorded = RecordedMessages()
    let logger = Logger(label: "test") { _ in RecordingLogHandler(recorded: recorded) }
    let failure = "warning cannot browse for : serviceBrowsingUnavailable"

    let broker = await OcaConnectionBroker(serviceTypes: [.none], logger: logger)
    #expect(recorded.all == [failure])

    await broker.refreshBrowsing()
    #expect(recorded.all == [failure, failure])
  }
  #endif
}

#endif
