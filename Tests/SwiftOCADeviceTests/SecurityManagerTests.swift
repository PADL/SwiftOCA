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

@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
import XCTest

/// Lets any controller do what only an administrator should.
private final class OpenSecurityManager: SwiftOCADevice.OcaSecurityManager {
  override func ensureReadable(by controller: any OcaController, command: Ocp1Command) async throws {}
  override func ensureWritable(by controller: any OcaController, command: Ocp1Command) async throws {}
}

final class SecurityManagerTests: XCTestCase {
  /// The model has no method to read `secureControlData`, and the first method of its level
  /// turns control security on: a controller that refreshes the object must not call it.
  func testReadingThePropertiesDoesNotEnableControlSecurity() async throws {
    let device = OcaDevice()
    let manager = try await OpenSecurityManager(
      objectNumber: OcaSecurityManagerONo,
      role: "SecurityManager",
      deviceDelegate: device,
      addToRootBlock: false
    )
    try await device.initializeDefaultObjects(securityManager: manager)
    let endpoint = try await OcaLocalDeviceEndpoint(device: device)
    let endpointTask = Task { do { try await endpoint.run() } catch {} }
    defer { endpointTask.cancel() }
    let connection = await OcaLocalConnection(endpoint)
    try await connection.connect()

    let object: SwiftOCA.OcaSecurityManager = try await connection.resolve(
      objectOfUnknownClass: OcaSecurityManagerONo
    )
    _ = try? await object.$secureControlData._getValue(object, flags: [])
    let isEnabledByReading = await manager.secureControlData
    XCTAssertFalse(isEnabledByReading)

    try await object.enableControlSecurity()
    let isEnabled = await manager.secureControlData
    XCTAssertTrue(isEnabled)
    try await connection.disconnect()
  }
}
