//
// Copyright (c) 2024-2026 PADL Software Pty Ltd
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

import AsyncAlgorithms
import AsyncExtensions
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Logging
@_spi(SwiftOCAPrivate)
import SwiftOCA

package let OcaMaximumConcurrentPdus = 32

/// How far ahead `lastMessageReceivedTime` is set while expiry is suspended: longer than
/// any handler could take, and small enough to add to an instant without overflow.
private let OcaExpirySuspension = Duration.seconds(365 * 24 * 60 * 60)

package struct OcaMessageList: Sendable {
  let responseRequired: Bool
  let messages: [Ocp1Message]

  private init(responseRequired: Bool, messages: [Ocp1Message]) {
    self.responseRequired = responseRequired
    self.messages = messages
  }

  private init(messageType: OcaMessageType, messages: [Ocp1Message]) {
    self.init(responseRequired: messageType == .ocaCmdRrq, messages: messages)
  }

  /// OCP.1 framing; backends that only speak OCP.1 use this.
  package init(messagePduData data: Data) throws {
    try self.init(messagePduData: data, controlProtocol: .ocp1)
  }

  package init(messagePduData data: Data, controlProtocol: OcaControlProtocol) throws {
    let (messageType, messages) = try controlProtocol.decodePdu(data)
    self.init(messageType: messageType, messages: messages)
  }

  /// Whether this and the commands before it are to be carried out in turn. Not if all it has may
  /// last for minutes, or end one that does: a LockWait or a firmware update, or a device reset.
  var isOrdered: Bool {
    messages.contains {
      guard let command = $0 as? Ocp1Command else { return false }
      return command.targetONo != OcaLockManagerONo && command.targetONo != OcaFirmwareManagerONo
    }
  }
}

// OcaControllerPrivate should eventually be merged into OcaController once we are ready to
// support out-of-tree endpoints

package protocol OcaControllerInternal: OcaControllerQueuedSending, Actor {
  associatedtype Endpoint: OcaDeviceEndpointPrivate

  nonisolated var connectionPrefix: String { get }

  /// get an identifier used for logging
  nonisolated var identifier: String { get }

  var endpoint: Endpoint? { get }

  /// a sequence of message lists, indicating whether a response is required
  var messages: AnyAsyncSequence<OcaMessageList> { get }

  /// last message sent time
  var lastMessageSentTime: ContinuousClock.Instant { get set }

  /// last message received time
  var lastMessageReceivedTime: ContinuousClock.Instant { get set }

  /// keep alive interval
  var heartbeatTime: Duration { get set }

  /// keep alive task
  var keepAliveTask: Task<(), Error>? { get set }

  /// `nil` for datagram transports, which write whole PDUs. Stream transports resume a
  /// write from an offset, which is what lets two concurrent writers interleave.
  var writeQueue: OcaWriteQueue? { get }

  /// The largest PDU a packet transport can send; `nil` (the default) for a stream.
  nonisolated var maximumSendPduSize: Int? { get }

  /// Reach this only through `sendMessages`, which serialises on `writeQueue`. Stream
  /// backends resume writes from an offset, so two callers here at once interleave their
  /// PDUs on the wire.
  func sendOcp1EncodedData(_ data: Data) async throws

  /// close the underlying connection (if any)
  func close() async throws
}

/// When using UDP, the Controller sends a Keep-alive message to the Device before sending other
/// messages. A Device using UDP ignores all messages received from a Controller prior to receipt of
/// a Keep-alive message from that Controller.
package protocol OcaControllerDatagramSemantics: Actor {
  var isOpen: Bool { get }

  func didOpen()
}

package extension OcaControllerInternal {
  nonisolated var maximumSendPduSize: Int? { nil }
}

/// The largest PDU a UDP controller sends: what one Ethernet frame carries over IPv6, so
/// that a PDU of several messages is not fragmented.
package let Ocp1MaximumDatagramSendPduSize = Ocp1MaximumDatagramPduSize - 48

/// The longest heartbeat a controller gets, whatever it asks for, so that a peer that has
/// gone away, or gone silent, is forgotten within three minutes rather than days.
package let Ocp1MaximumHeartbeatTime = Duration.seconds(60)

/// The most datagram controllers one endpoint keeps; one datagram makes a controller, so
/// without a bound a spoofed packet per source address grows the table. Per endpoint.
package let OcaMaximumDatagramControllers = 64

package extension OcaControllerInternal {
  /// handle a single message
  private func _handle<Endpoint: OcaDeviceEndpointPrivate>(
    for endpoint: Endpoint,
    message: Ocp1Message
  ) async throws -> Ocp1Response? {
    let controller = self as! Endpoint.ControllerType
    var response: Ocp1Response?

    let datagramController = self as? OcaControllerDatagramSemantics
    if let datagramController {
      if message is Ocp1KeepAlive1 || message is Ocp1KeepAlive2 {
        await datagramController.didOpen()
      } else if await datagramController.isOpen == false {
        endpoint.logger.info("received non-keepalive message \(message) before open")
        throw Ocp1Error.invalidMessageType
      }
    }

    // AES70-3 has a datagram peer keep sending keepalives, so for one, zero (none, on a
    // stream) means the longest heartbeat allowed: expiry stays armed and the peer is kept
    // for three minutes rather than forever. A stream controller asking for none gets none,
    // and one asking for more gets the longest, so that a silent one is still forgotten.
    func clamped(_ requested: Duration) -> Duration {
      guard requested != .zero else {
        return datagramController != nil ? Ocp1MaximumHeartbeatTime : .zero
      }
      return min(requested, Ocp1MaximumHeartbeatTime)
    }

    switch message {
    case let command as Ocp1Command:
      endpoint.logger.command(command, on: controller)
      let commandResponse = await endpoint.device.handleCommand(command, from: controller)
      response = Ocp1Response(
        handle: command.handle,
        statusCode: commandResponse.statusCode,
        parameters: commandResponse.parameters
      )
    case let keepAlive as Ocp1KeepAlive1:
      heartbeatTime = clamped(.seconds(keepAlive.heartBeatTime))
    case let keepAlive as Ocp1KeepAlive2:
      heartbeatTime = clamped(.milliseconds(keepAlive.heartBeatTime))
    case let reset as Ocp2DeviceReset:
      // AES70-4 defines no response
      do {
        try await endpoint.device.deviceManager.reset(key: reset.resetKey, from: controller)
        endpoint.logger.notice("device reset requested by \(controller)")
      } catch {
        endpoint.logger.warning("device reset requested by \(controller) refused: \(error)")
      }
    default:
      endpoint.logger.info("received unknown message \(message)")
      throw Ocp1Error.invalidMessageType
    }

    if let response {
      endpoint.logger.response(response, on: controller)
    }

    return response
  }

  /// To be called as messages are received, which may be some time before they are handled.
  func updateLastMessageReceivedTime() {
    lastMessageReceivedTime = .now
  }

  /// handle a list of messages
  func handle(
    for endpoint: some OcaDeviceEndpointPrivate,
    messageList: OcaMessageList
  ) async throws {
    let responses = try await execute(messageList, for: endpoint)
    try await respond(to: messageList, with: responses, for: endpoint)
  }

  private func execute(
    _ messageList: OcaMessageList,
    for endpoint: some OcaDeviceEndpointPrivate
  ) async throws -> [Ocp1Message] {
    for message in messageList.messages {
      endpoint.traceMessage(message, controller: self, direction: .rx)
    }

    var responses = [Ocp1Message]()
    if messageList.responseRequired { responses.reserveCapacity(messageList.messages.count) }
    for message in messageList.messages {
      // note for stream connections this will only throw for invalidMessageType
      if let response = try await _handle(for: endpoint, message: message),
         messageList.responseRequired
      {
        responses.append(response)
      }
    }
    return responses
  }

  private func respond(
    to messageList: OcaMessageList,
    with responses: [Ocp1Message],
    for endpoint: some OcaDeviceEndpointPrivate
  ) async throws {
    if messageList.responseRequired {
      for response in responses {
        endpoint.traceMessage(response, controller: self, direction: .tx)
      }
      try await sendMessages(responses, type: .ocaRsp)
    }
  }

  /// handle messages until an error. Commands are carried out one PDU at a time, in the order
  /// that they came, but reading goes on meanwhile so that keepalives are not held up.
  func handle<Endpoint: OcaDeviceEndpointPrivate>(for endpoint: Endpoint) async {
    let controller = self as! Endpoint.ControllerType

    endpoint.logger.info("controller added", controller: controller)
    await endpoint.add(controller: controller)

    // Errors from `messages` are caught inside the group, so that when the connection
    // ends the group waits for the commands still running rather than cancelling them.
    await withTaskGroup(of: Void.self) { group in
      var activePdus = 0
      var lastOrderedPdu: Task<[Ocp1Message]?, Never>?
      do {
        for try await messageList in messages {
          if activePdus == OcaMaximumConcurrentPdus {
            // No PDU is read until a handler finishes, so keepalives from the
            // controller wait unread: suspend expiry meanwhile, and restart it from
            // when reading resumes. Those waiting for an earlier command count too.
            // A peer that goes away meanwhile is only noticed once a handler finishes,
            // which is also when the group below would let the controller be removed.
            lastMessageReceivedTime = .now + OcaExpirySuspension
            _ = await group.next()
            activePdus -= 1
          }
          updateLastMessageReceivedTime()
          activePdus += 1
          let isOrdered = messageList.isOrdered
          let previous = isOrdered ? lastOrderedPdu : nil
          let pdu = Task<[Ocp1Message]?, Never> { [weak self, weak endpoint] in
            // cancellation does not cut this short, so the order is kept then too
            _ = await previous?.value
            guard let self, let endpoint else { return nil }
            return try? await execute(messageList, for: endpoint)
          }
          if isOrdered { lastOrderedPdu = pdu }
          // responses are sent here, so that a peer slow to read them does not hold up its commands
          group.addTask { [weak self, weak endpoint] in
            let responses = await withTaskCancellationHandler {
              await pdu.value
            } onCancel: {
              pdu.cancel()
            }
            guard let self, let endpoint, let responses else { return }
            try? await respond(to: messageList, with: responses, for: endpoint)
          }
        }
      } catch Ocp1Error.notConnected {
      } catch {
        endpoint.logger.error(error, controller: controller)
      }
    }

    await endpoint.unlockAndRemove(controller: controller)
    endpoint.logger.info("controller removed", controller: controller)
  }

  /// returns `true` if insufficient keepalives were received to keep connection fresh
  private func connectionIsStale(_ now: ContinuousClock.Instant) -> Bool {
    lastMessageReceivedTime + (heartbeatTime * 3) < now
  }

  // queued, so that a peer that has stopped reading cannot keep the staleness check from running
  private func sendKeepAlive() async throws {
    try await queueMessages(
      [Ocp1KeepAlive.keepAlive(interval: heartbeatTime)],
      type: .ocaKeepAlive
    )
  }

  func cancelKeepAlive() {
    keepAliveTask?.cancel()
    keepAliveTask = nil
  }

  /// Oca-3 notes that both controller and device send `KeepAlive` messages if they haven't
  /// yet received (or sent) another message during `HeartbeatTime`.
  func heartbeatTimeDidChange(from oldValue: Duration) {
    if heartbeatTime == .zero {
      cancelKeepAlive()
    } else if heartbeatTime != oldValue || keepAliveTask == nil {
      // if we have a keepalive interval and it has changed, or we haven't yet started
      // the keepalive task, (re)start it
      cancelKeepAlive()
      keepAliveTask = Task<(), Error> { [weak self, weak endpoint] in
        do {
          repeat {
            guard let self else { break }
            let heartbeatTime = await heartbeatTime
            let now = ContinuousClock.now
            if await connectionIsStale(now) {
              guard !Task.isCancelled else { break }
              await endpoint?.unlockAndRemove(controller: self as! Endpoint.ControllerType)
              endpoint?.logger.info("expired controller", controller: self)
              break
            }
            let lastMessageSentTime = await lastMessageSentTime
            let timeSinceLastMessageSent = ContinuousClock.now - lastMessageSentTime
            var sleepTime = heartbeatTime
            if timeSinceLastMessageSent >= heartbeatTime {
              try await sendKeepAlive()
            } else {
              sleepTime -= timeSinceLastMessageSent
            }
            try await Task.sleep(for: sleepTime)
          } while !Task.isCancelled
        } catch {
          guard let self, !Task.isCancelled else { return }
          await endpoint?.unlockAndRemove(controller: self as! Endpoint.ControllerType)
          endpoint?.logger.info("keepAlive task failed", controller: self)
        }
      }
    }
  }

  func decodeMessages(from messagePduData: Data) throws -> OcaMessageList {
    try OcaMessageList(messagePduData: messagePduData, controlProtocol: controlProtocol)
  }

  func sendMessages(
    _ messages: [Ocp1Message],
    type messageType: OcaMessageType
  ) async throws {
    for data in try encodePdus(messages, type: messageType) {
      if let writeQueue {
        try await writeQueue.serialised { [self] in
          try await sendOcp1EncodedData(data)
        }
      } else {
        try await sendOcp1EncodedData(data)
      }
    }
  }

  /// Without a write queue, a datagram transport, a send is a single call that does not
  /// wait on the peer, so it is made here.
  func queueMessages(
    _ messages: [Ocp1Message],
    type messageType: OcaMessageType
  ) async throws {
    guard let writeQueue else {
      try await sendMessages(messages, type: messageType)
      return
    }
    let wasOverBudget = writeQueue.isOverBudget
    do {
      for data in try encodePdus(messages, type: messageType) {
        try writeQueue.enqueue(bytes: data.count, maximumBacklogBytes: OcaMaximumWriteBacklogBytes) { [self] in
          try await sendOcp1EncodedData(data)
        }
      }
    } catch Ocp1Error.writeBacklogExceeded {
      // the first refusal expires the controller; the rest, until it is gone, say nothing
      if !wasOverBudget {
        endpoint?.logger.info("expired controller: \(writeQueue.backlogBytes) bytes not taken", controller: self)
        await endpoint?.unlockAndRemove(controller: self as! Endpoint.ControllerType)
      }
      throw Ocp1Error.notConnected
    }
  }

  /// The PDUs carrying `messages`: on a packet transport, several may need more than one.
  private func encodePdus(_ messages: [Ocp1Message], type messageType: OcaMessageType) throws -> [Data] {
    lastMessageSentTime = .now
    return try controlProtocol.encodePdus(messages, type: messageType, maximumSize: maximumSendPduSize)
  }
}

extension OcaDevice {
  package typealias ReadCallback = @Sendable (Int) async throws -> Data

  /// Reads and decodes one PDU. `reader` is owned by the calling receive loop and
  /// carries buffered bytes from one call to the next on stream transports.
  static func _receiveMessages(
    reader: any OcaPduReader,
    controlProtocol: OcaControlProtocol,
    read: (_ count: Int, _ awaitingAllRead: Bool) async throws -> Data
  ) async throws -> OcaMessageList {
    let messagePduData = try await reader.nextPdu(read: read)
    return try OcaMessageList(messagePduData: messagePduData, controlProtocol: controlProtocol)
  }

  /// OCP.1-only convenience for backends with an exact-length read: OCP.1 always
  /// awaits all of a read. `reader` is made once per connection, by its receive task.
  @concurrent
  package static func receiveMessages(
    reader: Ocp1PduReader,
    _ read: ReadCallback
  ) async throws -> OcaMessageList {
    try await _receiveMessages(
      reader: reader,
      controlProtocol: .ocp1,
      read: { count, _ in try await read(count) }
    )
  }

  static func asyncReceiveMessages(
    reader: any OcaPduReader,
    controlProtocol: OcaControlProtocol,
    read: (_ count: Int, _ awaitingAllRead: Bool) async throws -> Data
  ) async throws -> OcaMessageList {
    try await _receiveMessages(reader: reader, controlProtocol: controlProtocol, read: read)
  }
}

package protocol OcaControllerInternalLightweightNotifyingInternal: OcaControllerLightweightNotifying {
  func sendOcp1EncodedData(
    _ data: Data,
    to destinationAddress: OcaNetworkAddress
  ) async throws
}

package extension OcaControllerInternalLightweightNotifyingInternal {
  func sendMessage(
    _ message: Ocp1Message,
    type messageType: OcaMessageType,
    to destinationAddress: OcaNetworkAddress
  ) async throws {
    try await sendOcp1EncodedData(controlProtocol.encodePdu(
      [message],
      type: messageType
    ), to: destinationAddress)
  }
}

/// https://www.swiftbysundell.com/articles/async-and-concurrent-forEach-and-map/
extension Sequence {
  func asyncForEach(
    _ operation: @Sendable (Element) async throws -> ()
  ) async rethrows {
    for element in self {
      try await operation(element)
    }
  }
}
