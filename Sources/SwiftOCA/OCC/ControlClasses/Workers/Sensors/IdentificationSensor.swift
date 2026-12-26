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

open class OcaIdentificationSensor: OcaSensor, @unchecked Sendable {
  override open class var classID: OcaClassID { OcaClassID("1.1.2.6") }

  public static let identifyEventID = OcaEventID(defLevel: 4, eventIndex: 1)

  override open class var eventDataTypes: [OcaEventID: any (Codable & Sendable).Type] {
    super.eventDataTypes.merging([
      identifyEventID: OcaEmptyEventData.self,
    ]) { _, new in new }
  }

  @OcaConnectionActor
  public var identifyEvents: AsyncStream<()> {
    AsyncStream { continuation in
      Task { [weak connectionDelegate] in
        guard let connectionDelegate else {
          continuation.finish()
          return
        }

        let event = OcaEvent(emitterONo: objectNumber, eventID: Self.identifyEventID)

        do {
          let cancellable = try await connectionDelegate.addSubscription(
            label: "com.padl.SwiftOCA.OcaIdentificationSensor",
            event: event,
            callback: { _, _ in
              continuation.yield(())
            }
          )

          continuation.onTermination = { [weak connectionDelegate] _ in
            Task {
              try? await connectionDelegate?.removeSubscription(cancellable)
            }
          }
        } catch {
          continuation.finish()
        }
      }
    }
  }
}
