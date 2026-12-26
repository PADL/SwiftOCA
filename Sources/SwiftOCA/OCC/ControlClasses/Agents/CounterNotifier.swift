//
// Copyright (c) 2023 PADL Software Pty Ltd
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

@OcaClass
open class OcaCounterNotifier: OcaAgent, @unchecked Sendable {
  override open class var classID: OcaClassID { OcaClassID("1.2.18") }

  public static let counterUpdateEventID = OcaEventID(defLevel: 3, eventIndex: 1)

  override open class var eventDataTypes: [OcaEventID: any (Codable & Sendable).Type] {
    super.eventDataTypes.merging([
      counterUpdateEventID: OcaCounterUpdateEventData.self,
    ]) { _, new in new }
  }

  @OcaProperty(
    propertyID: OcaPropertyID("3.1"),
    getMethodID: OcaMethodID("3.2"),
    setMethodID: OcaMethodID("3.3"),
    ocp2GetName: "Parameters",
    ocp2SetName: "Parameters"
  )
  public var filterParameters: OcaProperty<OcaCounterNotifierFilterParameters>.PropertyValue

  @OcaMethod("3.1", name: "GetLastUpdate", resultNames: ["Notifications"])
  public func getLastUpdate() async throws -> OcaList<OcaCounterUpdate>
}
