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

/// Queues one controller's commands to each object, so that they are carried out in the order
/// that they came, though each PDU has a task of its own.
///
/// State is guarded by the controller's isolation, as `OcaWriteQueue`'s is by its owner's: use
/// the queue only from there.
package final class OcaCommandQueue: @unchecked Sendable {
  /// A command's place in the queue for its object.
  package struct Ticket {
    fileprivate let target: OcaONo
    /// How many commands to the object are to be done before this one.
    fileprivate let number: UInt64
  }

  /// The commands to an object, counted from when it last had none to be done.
  private struct Count {
    var queued: UInt64 = 0
    var finished: UInt64 = 0
  }

  /// Only for objects that have commands to be done.
  private var counts = [OcaONo: Count]()
  /// At most one for each PDU in progress, as a PDU's commands are carried out in turn.
  private var waiters = [(ticket: Ticket, continuation: UnsafeContinuation<(), Never>)]()

  /// Takes tickets for a PDU's commands, which are for its first messages. They are taken all
  /// at once, so that no two PDUs can wait for each other.
  func enqueue(_ messages: [Ocp1Message]) -> [Ticket] {
    var tickets = [Ticket]()
    tickets.reserveCapacity(messages.count)
    for message in messages {
      // LockWait may last until a later PDU's AbortWaits, which must not be behind it, nor
      // behind the commands that follow it in its PDU
      guard let command = message as? Ocp1Command,
            command.targetONo != OcaLockManagerONo else { break }
      let target = command.targetONo
      tickets.append(Ticket(target: target, number: counts[target]?.queued ?? 0))
      counts[target, default: Count()].queued += 1
    }
    return tickets
  }

  /// Returns once the commands before it are done. Cancellation does not cut this short, as
  /// the commands would then be carried out all at once.
  func wait(_ ticket: Ticket, isolation: isolated (any Actor)? = #isolation) async {
    guard let count = counts[ticket.target], count.finished < ticket.number else { return }
    await withUnsafeContinuation { waiters.append((ticket, $0)) }
  }

  /// Lets the command after it be carried out. To be called once for each ticket.
  func finish(_ ticket: Ticket) {
    guard var count = counts[ticket.target] else { return }
    count.finished += 1
    counts[ticket.target] = count.finished < count.queued ? count : nil
    if let index = waiters.firstIndex(where: {
      $0.ticket.target == ticket.target && $0.ticket.number <= count.finished
    }) {
      waiters.remove(at: index).continuation.resume()
    }
  }
}
