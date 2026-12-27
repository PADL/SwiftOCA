//
// Copyright (c) 2023-2026 PADL Software Pty Ltd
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

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

private let subscriber = OcaMethod(oNo: 1055, methodID: OcaMethodID("1.1"))

public extension OcaConnection {
  /// a token that can be used by the client to unsubscribe
  final class SubscriptionCancellable: Hashable, Sendable, CustomStringConvertible {
    public static func == (
      lhs: OcaConnection.SubscriptionCancellable,
      rhs: OcaConnection.SubscriptionCancellable
    ) -> Bool {
      if let lhsLabel = lhs.label, let rhsLabel = rhs.label {
        lhsLabel == rhsLabel && lhs.event == rhs.event
      } else {
        lhs === rhs
      }
    }

    public func hash(into hasher: inout Hasher) {
      if let label {
        label.hash(into: &hasher)
        event.hash(into: &hasher)
      } else {
        ObjectIdentifier(self).hash(into: &hasher)
      }
    }

    // an optional label (reverse-DNS naming style recommended). Non-anonymous cancellables
    // are equal if their addresses equal; named cancellables are equal if their label and
    // events are equal.

    public let label: String?
    public let event: OcaEvent
    public let callback: OcaSubscriptionCallback
    /// Delivers event data as it arrived, so OCP.2 data is serialised only for a
    /// `callback` that wants bytes.
    let deliver: OcaEventDataHandler

    /// What has come and is still to be delivered, in order.
    @OcaConnectionActor
    private var pending = ArraySlice<OcaEncodedEventData>()
    @OcaConnectionActor
    private var isDelivering = false

    init(label: String?, event: OcaEvent, callback: @escaping OcaSubscriptionCallback) {
      self.label = label
      self.event = event
      self.callback = callback
      deliver = { event, eventData in try await callback(event, eventData.data) }
    }

    init(
      label: String?,
      event: OcaEvent,
      format: OcaParameterFormat,
      handler: @escaping OcaEventDataHandler
    ) {
      self.label = label
      self.event = event
      callback = { event, data in try await handler(event, OcaEncodedEventData(data, format: format)) }
      deliver = handler
    }

    /// Delivers `eventData` once all that came before it has been, without waiting for that:
    /// a callback may itself wait for something else that the connection is to receive.
    @OcaConnectionActor
    fileprivate func enqueue(_ eventData: OcaEncodedEventData) {
      pending.append(eventData)
      guard !isDelivering else { return }
      isDelivering = true
      Task {
        while let eventData = pending.popFirst() {
          try? await deliver(event, eventData)
        }
        // a slice keeps what has been removed from it
        pending = []
        isDelivering = false
      }
    }

    /// Delivers nothing more, except what is already being delivered.
    @OcaConnectionActor
    fileprivate func discardPending() {
      pending = []
    }

    public var description: String {
      if let label {
        "event: \(event), label: \(label)"
      } else {
        "event: \(event)"
      }
    }
  }

  func isSubscribed(event: OcaEvent) -> Bool {
    subscriptions[event] != nil
  }

  /// OCP.2 supports only EV2 subscriptions; OCP.1 keeps the EV1 form for the
  /// widest device compatibility.
  private func _addSubscription(_ event: OcaEvent) async throws {
    switch controlProtocol {
    case .ocp1:
      try await subscriptionManager.addSubscription(
        event: event,
        subscriber: subscriber,
        subscriberContext: OcaBlob(),
        notificationDeliveryMode: .normal,
        destinationInformation: OcaNetworkAddress()
      )
    #if NonEmbeddedBuild
    case .ocp2:
      try await subscriptionManager.addSubscription2(
        event: event,
        notificationDeliveryMode: .normal,
        destinationInformation: OcaNetworkAddress()
      )
    #endif
    }
  }

  private func _removeSubscription(_ event: OcaEvent) async throws {
    switch controlProtocol {
    case .ocp1:
      try await subscriptionManager.removeSubscription(event: event, subscriber: subscriber)
    #if NonEmbeddedBuild
    case .ocp2:
      try await subscriptionManager.removeSubscription2(
        event: event,
        notificationDeliveryMode: .normal,
        destinationInformation: OcaNetworkAddress()
      )
    #endif
    }
  }

  func isSubscribed(_ cancellable: SubscriptionCancellable) -> Bool {
    guard let eventSubscriptions = subscriptions[cancellable.event] else { return false }
    return eventSubscriptions.subscriptions.contains(cancellable)
  }

  /// `callback` is given one notification at a time, in the order that they come: the next
  /// only once it has returned, so it must not wait for another of the same subscription's.
  func addSubscription(
    label: String? = nil,
    event: OcaEvent,
    callback: @escaping OcaSubscriptionCallback
  ) async throws -> SubscriptionCancellable {
    try await _addSubscription(SubscriptionCancellable(label: label, event: event, callback: callback))
  }

  /// A subscription handed event data as it arrived: OCP.1 bytes, or OCP.2 data
  /// already parsed. Named apart from `addSubscription` so a trailing closure that
  /// ignores its arguments stays unambiguous for public callers.
  package func addEventDataSubscription(
    label: String? = nil,
    event: OcaEvent,
    handler: @escaping OcaEventDataHandler
  ) async throws -> SubscriptionCancellable {
    try await _addSubscription(SubscriptionCancellable(
      label: label,
      event: event,
      format: controlProtocol.parameterFormat,
      handler: handler
    ))
  }

  private func _addSubscription(_ cancellable: SubscriptionCancellable) async throws
    -> SubscriptionCancellable
  {
    let event = cancellable.event
    if let eventSubscriptions = subscriptions[event] {
      precondition(!eventSubscriptions.subscriptions.isEmpty)
      if eventSubscriptions.subscriptions.contains(cancellable) {
        throw Ocp1Error.alreadySubscribedToEvent(event)
      }
      eventSubscriptions.subscriptions.insert(cancellable)
    } else {
      let eventSubscriptions = EventSubscriptions()
      eventSubscriptions.subscriptions.insert(cancellable)
      // inserted before the await so concurrent callers coalesce onto this
      // subscription rather than each issuing their own
      subscriptions[event] = eventSubscriptions

      do {
        try await _addSubscription(event)
      } catch {
        // roll back, otherwise isSubscribed(event:) reports true with nothing
        // registered on the device and callers never retry
        eventSubscriptions.subscriptions.remove(cancellable)
        if eventSubscriptions.subscriptions.isEmpty {
          subscriptions[event] = nil
        }
        throw error
      }
      logger.trace("addSubscription: added new OCA subscription for \(event)")
    }
    logger.trace("addSubscription: added \(cancellable) to subscription set")

    return cancellable
  }

  func removeSubscription(_ cancellable: SubscriptionCancellable) async throws {
    guard let eventSubscriptions = subscriptions[cancellable.event],
          eventSubscriptions.subscriptions.contains(cancellable)
    else {
      throw Ocp1Error.notSubscribedToEvent
    }

    eventSubscriptions.subscriptions.remove(cancellable)?.discardPending()
    logger.trace("removeSubscription: removed \(cancellable) from subscription set")
    if eventSubscriptions.subscriptions.isEmpty {
      subscriptions[cancellable.event] = nil
      try await _removeSubscription(cancellable.event)
      logger.trace("removeSubscription: removed OCA subscription for \(cancellable.event)")
    }
  }

  internal func removeSubscriptions() async {
    await withTaskGroup(of: Void.self, returning: Void.self) { taskGroup in
      for event in subscribedEvents {
        taskGroup.addTask { [self] in
          try? await _removeSubscription(event)
        }
      }
    }
    subscriptions.values.forEach { $0.subscriptions.forEach { $0.discardPending() } }
    subscriptions.removeAll()
  }

  func addSubscriptions(events: [OcaEvent]) async {
    let logger = logger
    await withTaskGroup(of: Void.self, returning: Void.self) { taskGroup in
      for event in events {
        taskGroup.addTask { [self] in
          do {
            try await _addSubscription(event)
            logger.trace("\(self): addSubscriptions: refreshed \(event)")
          } catch is CancellationError {
            logger.debug("\(self): addSubscriptions: cancelled refreshing \(event)")
          } catch Ocp1Error.notConnected {
            logger.debug("\(self): addSubscriptions: aborted refreshing \(event) (not connected)")
          } catch {
            logger.warning("\(self): addSubscriptions: failed to refresh \(event): \(error)")
          }
        }
      }
    }
  }

  internal func refreshSubscriptions() async {
    await addSubscriptions(events: Array(subscribedEvents))
  }

  internal func notifySubscribers(of event: OcaEvent, with eventData: OcaEncodedEventData) {
    guard let eventSubscriptions = subscriptions[event] else { return }

    for subscription in eventSubscriptions.subscriptions {
      subscription.enqueue(eventData)
    }
  }

  var subscribedEvents: [OcaEvent] { Array(subscriptions.keys) }
}
