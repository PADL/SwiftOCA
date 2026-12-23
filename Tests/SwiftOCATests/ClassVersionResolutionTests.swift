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

@testable import SwiftOCA
import Testing

private final class MockConnection: OcaConnection {
  override nonisolated var connectionPrefix: String {
    "oca/mock"
  }
}

/// A device may implement a different version of a class from the one here.
struct ClassVersionResolutionTests {
  private let oNo: OcaONo = 10001

  private func identification(
    _ classID: OcaClassID,
    version: OcaClassVersionNumber
  ) -> OcaObjectIdentification {
    OcaObjectIdentification(
      oNo: oNo,
      classIdentification: OcaClassIdentification(classID: classID, classVersion: version)
    )
  }

  @Test(arguments: [-1, 0, 1])
  func anObjectOfAnyVersionIsResolvedAgain(difference: Int) async throws {
    let connection = await MockConnection()
    let version = OcaClassVersionNumber(Int(OcaGain.classVersion) + difference)
    let gain = identification(OcaGain.classID, version: version)

    let first: OcaGain = try await connection.resolve(object: gain)
    let second: OcaGain = try await connection.resolve(object: gain)
    #expect(first === second)
  }

  @Test
  func aMoreSpecificClassReplacesTheProxyWhateverItsVersion() async throws {
    let connection = await MockConnection()
    let _: OcaRoot = try await connection.resolve(
      object: identification(OcaWorker.classID, version: OcaWorker.classVersion)
    )
    let gain: OcaRoot = try await connection.resolve(
      object: identification(OcaGain.classID, version: OcaWorker.classVersion + 1)
    )
    #expect(gain is OcaGain)
  }

  @Test
  func anUnrelatedClassIsStillRefused() async throws {
    let connection = await MockConnection()
    let _: OcaRoot = try await connection.resolve(
      object: identification(OcaGain.classID, version: OcaGain.classVersion)
    )
    await #expect(throws: Ocp1Error.objectClassIsNotSubclass) {
      let _: OcaRoot = try await connection.resolve(
        object: identification(OcaMute.classID, version: OcaMute.classVersion)
      )
    }
  }
}
