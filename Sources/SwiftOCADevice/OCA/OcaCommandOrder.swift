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

/// The order in which one controller's commands to each object came, for them to be carried
/// out in, though each PDU has a task of its own.
///
/// State is guarded by the controller's isolation, which `join`, and a turn's `finish`, are
/// to be called from.
package final class OcaCommandOrder: @unchecked Sendable {
  /// A command's place among its controller's to the same object.
  package struct Turn {
    fileprivate let order: OcaCommandOrder
    fileprivate let target: OcaONo
    fileprivate let number: UInt64
    fileprivate let previous: AsyncStream<Never>?
    fileprivate let finished: AsyncStream<Never>.Continuation

    /// Returns once the command before it is done.
    func wait() async {
      guard let previous else { return }
      for await _ in previous {}
    }

    /// Lets the command after it be carried out. Finishing again does nothing.
    func finish() {
      if order.last[target]?.number == number {
        order.last[target] = nil
      }
      finished.finish()
    }
  }

  /// The last command to each object that has any to be done.
  private var last = [OcaONo: (number: UInt64, finished: AsyncStream<Never>)]()
  private var nextNumber: UInt64 = 0

  /// Takes a turn for each message that has to wait for one. All of a PDU's are taken at
  /// once, so no two PDUs can wait for each other.
  func join(_ messages: [Ocp1Message]) -> [Turn?] {
    messages.map { message in
      // AbortWaits has to be carried out while LockWait waits
      guard let command = message as? Ocp1Command,
            command.targetONo != OcaLockManagerONo else { return nil }
      return join(target: command.targetONo)
    }
  }

  private func join(target: OcaONo) -> Turn {
    let (stream, continuation) = AsyncStream.makeStream(of: Never.self)
    let number = nextNumber
    nextNumber += 1
    let previous = last.updateValue((number, stream), forKey: target)?.finished
    return Turn(
      order: self,
      target: target,
      number: number,
      previous: previous,
      finished: continuation
    )
  }
}
