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
/// the queue and its tickets only from there.
package final class OcaCommandQueue {
  /// A command's place in the queue for its object.
  package final class Ticket: @unchecked Sendable {
    private weak var queue: OcaCommandQueue?
    private let target: OcaONo
    private var previous: Ticket?
    private var isFinished = false
    private var waiter: UnsafeContinuation<(), Never>?

    fileprivate init(queue: OcaCommandQueue, target: OcaONo) {
      self.queue = queue
      self.target = target
      previous = queue.last.updateValue(self, forKey: target)
    }

    /// Returns once the command before it is done. Cancellation does not cut this short, as
    /// the commands would then be carried out all at once.
    func wait(isolation: isolated (any Actor)? = #isolation) async {
      if let previous, !previous.isFinished {
        await withUnsafeContinuation { previous.waiter = $0 }
      }
      previous = nil
    }

    /// Lets the command after it be carried out. Finishing again does nothing.
    func finish() {
      guard !isFinished else { return }
      isFinished = true
      previous = nil
      if let queue, queue.last[target] === self {
        queue.last[target] = nil
      }
      waiter?.resume()
      waiter = nil
    }
  }

  /// The last command to each object that has any to be done.
  private var last = [OcaONo: Ticket]()

  /// Takes tickets for a PDU's commands, by their index in `messages`. They are taken all at
  /// once, so that no two PDUs can wait for each other.
  func enqueue(_ messages: [Ocp1Message]) -> [Int: Ticket] {
    var tickets = [Int: Ticket]()
    for (index, message) in messages.enumerated() {
      guard let command = message as? Ocp1Command else { continue }
      // LockWait may last until a later PDU's AbortWaits, which must not be behind it, nor
      // behind the commands that follow it in its PDU
      if command.targetONo == OcaLockManagerONo { break }
      tickets[index] = Ticket(queue: self, target: command.targetONo)
    }
    return tickets
  }
}
