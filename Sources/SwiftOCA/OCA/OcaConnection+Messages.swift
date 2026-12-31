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

extension OcaConnection {
  private func sendMessage(
    _ message: some _Ocp1MessageCodable,
    type messageType: OcaMessageType
  ) async throws {
    try await batcher.enqueue(message, type: messageType)
  }

  /// `command.handle` is assigned here, replacing whatever the caller set:
  /// only the connection knows which handles it has issued.
  public func sendCommand(_ command: consuming Ocp1Command) async throws {
    guard let monitor else {
      throw Ocp1Error.notConnected
    }

    monitor.allocateCommandHandle(&command, responseRequired: false)
    try await sendMessage(command, type: .ocaCmd)
  }

  /// How long to wait for the response to `command`; zero is for ever. The device answers
  /// `LockWait` only once it has the lock, or has waited for as long as it was asked to.
  private func responseTimeout(for command: Ocp1Command) -> Duration {
    let usual = responseTimeout
    guard usual > .zero, command.targetONo == OcaLockManagerONo,
          command.methodID == OcaLockManager.Methods.lockWait.methodID,
          let wait = try? command.parameters.decode(OcaLockManager.LockWaitParameters.self).timeout,
          wait > 0
    else { return usual }
    return usual + Duration(clamping: wait)
  }

  /// `command.handle` is assigned here, replacing whatever the caller set:
  /// only the connection knows which handles are in flight.
  public func sendCommandRrq(_ command: consuming Ocp1Command) async throws -> Ocp1Response {
    guard let monitor else {
      throw Ocp1Error.notConnected
    }

    let handle = monitor.allocateCommandHandle(&command, responseRequired: true)
    defer { monitor.releaseCommandHandle(handle) }

    let request = consume command
    let timeout = responseTimeout(for: request)

    // the connection's timer rather than a sleep of our own, which the runtime would keep
    // for the whole timeout after the response arrived
    return try await monitor.deadlines.withThrowingTimeout(
      of: timeout,
      operation: { [self] in
        try await sendMessage(request, type: .ocaCmdRrq)
        return try await monitor.response(for: handle)
      },
      onTimeout: {
        monitor.resumeTimedOut(handle: handle)
      }
    )
  }

  func sendKeepAlive() async throws {
    try await sendMessage(
      Ocp1KeepAlive.message(interval: effectiveHeartbeatTime),
      type: .ocaKeepAlive
    )
  }

  @Sendable
  func sendMessagePduData(
    _ messagePduData: Data
  ) async throws {
    let generation = connectionID
    if isMessageOriented {
      // nothing suspends before the write, so the generation cannot have changed
      guard try await write(messagePduData) == messagePduData.count else {
        throw Ocp1Error.pduSendingFailed
      }
    } else {
      try await writeQueue.serialised { [self] in
        // This check deliberately happens after queue acquisition: a write can
        // wait behind an old generation while reconnect installs a new transport.
        let currentGeneration = await connectionID
        guard generation == currentGeneration else { throw Ocp1Error.notConnected }
        guard try await write(messagePduData) == messagePduData.count else {
          throw Ocp1Error.pduSendingFailed
        }
      }
    }

    lastMessageSentTime = .now
  }
}
