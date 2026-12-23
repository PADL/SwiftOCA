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

#if canImport(FlyingFox)

import AsyncAlgorithms
import AsyncExtensions
import FlyingFox
import FlyingSocks
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import SwiftOCA

/// A remote WebSocket endpoint
package actor OcaFlyingFoxController: OcaControllerInternal, CustomStringConvertible {
  package nonisolated var flags: OcaControllerFlags {
    .supportsLocking
  }

  package nonisolated var connectionPrefix: String {
    _connectionPrefix
  }

  private nonisolated let _connectionPrefix: String
  private nonisolated let _usesTextFrames: Bool

  private let _messages: AsyncThrowingChannel<OcaMessageList, Error>
  private var receiveMessageTask: Task<(), Never>?
  private let output: AsyncChannel<WSMessage>
  package var endpoint: OcaFlyingFoxDeviceEndpoint?
  package nonisolated let identifier: String
  package let controlProtocol: OcaControlProtocol

  package var keepAliveTask: Task<(), Error>?
  package let writeQueue: OcaWriteQueue? = OcaWriteQueue()
  package var lastMessageReceivedTime = ContinuousClock.recentPast
  package var lastMessageSentTime = ContinuousClock.recentPast

  package var messages: AsyncExtensions.AnyAsyncSequence<OcaMessageList> {
    _messages.eraseToAnyAsyncSequence()
  }

  /// `output` takes a message only when the server has room to write it.
  init(
    endpoint: OcaFlyingFoxDeviceEndpoint?,
    controlProtocol: OcaControlProtocol,
    identifier: String,
    inputStream: AsyncStream<WSMessage>,
    output: AsyncChannel<WSMessage>
  ) {
    self.output = output
    self.endpoint = endpoint
    self.identifier = identifier
    self.controlProtocol = controlProtocol
    let usesTextFrames = controlProtocol.webSocketUsesTextFrames
    _usesTextFrames = usesTextFrames
    _connectionPrefix = controlProtocol.connectionPrefix(
      ocp1: OcaWebSocketTcpConnectionPrefix,
      ocp2: OcaJsonWebSocketTcpConnectionPrefix
    )
    let maximumPduSize = endpoint?.maximumPduSize ?? OcaControlProtocol.defaultMaximumPduSize
    let messagesChannel = AsyncThrowingChannel<OcaMessageList, Error>()
    _messages = messagesChannel
    receiveMessageTask = Task { [inputStream] in
      // consecutive frame payloads are a byte stream (AES70-3 8.4.3.4.4, AES70-4
      // 10.4.3.4.4), so one stream reader spans frames: a frame may hold several
      // PDUs, or part of one
      let reader = controlProtocol.makeReader(
        preservesPduBoundaries: false,
        maximumPduSize: maximumPduSize
      )
      nonisolated(unsafe) var frames = inputStream.makeAsyncIterator()
      /// Each failure sends one close frame. AES70-3 8.4.3.4.4: on OCP.1 a text frame
      /// closes with 1011 (UNEXPECTED), a malformed message with 1007 (BAD_DATA).
      /// AES70-4 10.4.3.4.4: on OCP.2 a binary frame closes with 1003, a malformed
      /// message with 1007, an over-long one with 1009.
      func fail(_ code: WSCloseCode, _ error: Error) async {
        await output.send(.close(code))
        messagesChannel.fail(error)
      }
      while true {
        let pdu: Data
        do {
          // a whole frame per read, whatever is asked for; the reader keeps the rest
          pdu = try await reader.nextPdu(read: { _, _ in
            try await Self.nextFrame(&frames, text: usesTextFrames)
          })
        } catch Ocp1Error.notConnected {
          messagesChannel.finish()
          return
        } catch Ocp1Error.invalidMessageType {
          await fail(usesTextFrames ? .unsupportedData : .unexpected, Ocp1Error.invalidMessageType)
          return
        } catch Ocp1Error.invalidPduSize {
          // AES70-3 has no code for an over-long PDU, which cannot be framed: bad data
          await fail(
            usesTextFrames ? .messageTooBig : .invalidFramePayload,
            Ocp1Error.invalidPduSize
          )
          return
        } catch Ocp1Error.invalidSyncValue {
          await fail(.invalidFramePayload, Ocp1Error.invalidSyncValue)
          return
        } catch {
          messagesChannel.fail(error)
          return
        }
        do {
          let messageList = try OcaMessageList(
            messagePduData: pdu,
            controlProtocol: controlProtocol
          )
          await messagesChannel.send(messageList)
        } catch {
          await fail(.invalidFramePayload, error)
          return
        }
      }
    }
  }

  /// The next frame's payload, requiring text frames on OCP.2 and binary on OCP.1. An
  /// empty frame adds nothing to the byte stream, so it is skipped rather than returned,
  /// which the reader would take for EOF.
  private static func nextFrame(
    _ frames: inout AsyncStream<WSMessage>.AsyncIterator,
    text: Bool
  ) async throws -> Data {
    while true {
      guard let message = await frames.next() else {
        throw Ocp1Error.notConnected
      }
      switch message {
      case let .data(data) where !text:
        if data.isEmpty { continue }
        return data
      case let .text(string) where text:
        if string.isEmpty { continue }
        return Data(string.utf8)
      case .close:
        throw Ocp1Error.notConnected
      default:
        throw Ocp1Error.invalidMessageType
      }
    }
  }

  package var heartbeatTime = Duration.seconds(0) {
    didSet {
      heartbeatTimeDidChange(from: oldValue)
    }
  }

  /// Returns once the server has taken `data`, so that the write backlog budget counts what
  /// a peer has yet to read, and expires one that has stopped reading. Returns too once the
  /// connection has ended, whichever side ended it, as nothing will take what is sent.
  package func sendOcp1EncodedData(_ data: Data) async throws {
    await output.send(_usesTextFrames ? .text(String(decoding: data, as: UTF8.self)) : .data(data))
  }

  package func close() async {
    receiveMessageTask?.cancel()
    receiveMessageTask = nil
    _messages.finish()
    output.finish()

    keepAliveTask?.cancel()
    keepAliveTask = nil
  }

  deinit {
    receiveMessageTask?.cancel()
    keepAliveTask?.cancel()
    _messages.finish()
    output.finish()
  }

  package nonisolated var description: String {
    "\(type(of: self))(address: \(identifier))"
  }
}

private extension WSCloseCode {
  /// AES70-3's UNEXPECTED, registered by RFC 6455 as Internal Error
  static let unexpected = WSCloseCode(1011, reason: "Unexpected")
}

#endif
