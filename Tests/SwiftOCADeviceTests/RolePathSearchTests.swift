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
@preconcurrency import XCTest

/// `findActionObjectsByRolePath` finds what a role path names, searching from the block it
/// is sent to.
final class RolePathSearchTests: XCTestCase {
  private actor Controller: OcaController {
    nonisolated var flags: OcaControllerFlags { [] }
    func sendMessages(_ messages: [Ocp1Message], type messageType: OcaMessageType) async throws {}
  }

  private var device: OcaDevice!
  private let controller = Controller()
  private var outer: SwiftOCADevice.OcaBlock<SwiftOCADevice.OcaRoot>!
  private var inner: SwiftOCADevice.OcaBlock<SwiftOCADevice.OcaRoot>!
  private var outerGain: SwiftOCADevice.OcaGain!
  private var innerGain: SwiftOCADevice.OcaGain!
  private var rootGain: SwiftOCADevice.OcaGain!
  private var twins: [SwiftOCADevice.OcaGain]!
  private var rootPlain: SwiftOCADevice.OcaRoot!

  override func setUp() async throws {
    device = OcaDevice()
    try await device.initializeDefaultObjects()
    // Outer/Gain, Outer/Inner/Gain and a Gain in the root block share a role
    outer = try await SwiftOCADevice.OcaBlock(role: "Outer", deviceDelegate: device)
    inner = try await SwiftOCADevice.OcaBlock(
      role: "Inner",
      deviceDelegate: device,
      addToRootBlock: false
    )
    try await outer.add(actionObject: inner)
    outerGain = try await SwiftOCADevice.OcaGain(
      role: "Gain",
      deviceDelegate: device,
      addToRootBlock: false
    )
    try await outer.add(actionObject: outerGain)
    innerGain = try await SwiftOCADevice.OcaGain(
      role: "Gain",
      deviceDelegate: device,
      addToRootBlock: false
    )
    try await inner.add(actionObject: innerGain)
    rootGain = try await SwiftOCADevice.OcaGain(role: "Gain", deviceDelegate: device)

    // two members of one block with one role
    twins = []
    for _ in 0..<2 {
      let twin = try await SwiftOCADevice.OcaGain(
        role: "Twin",
        deviceDelegate: device,
        addToRootBlock: false
      )
      try await outer.add(actionObject: twin)
      twins.append(twin)
    }

    // an object that is not ownable has its role alone for a role path, wherever it is
    rootPlain = try await SwiftOCADevice.OcaRoot(
      role: "Plain",
      deviceDelegate: device,
      addToRootBlock: false
    )
    try await device.rootBlock.add(actionObject: rootPlain)
    let innerPlain = try await SwiftOCADevice.OcaRoot(
      role: "Plain",
      deviceDelegate: device,
      addToRootBlock: false
    )
    try await inner.add(actionObject: innerPlain)
  }

  private func search(
    _ path: OcaNamePath,
    from block: SwiftOCADevice.OcaBlock<SwiftOCADevice.OcaRoot>? = nil
  ) async throws -> [OcaONo] {
    let rootBlock = await device.rootBlock!
    return try await (block ?? rootBlock).findActionObjectsByRolePath(
      searchPath: path,
      resultFlags: .oNo,
      from: controller
    ).compactMap(\.oNo)
  }

  func testEachPathNamesOneObject() async throws {
    let rootGain = try await search(["Gain"])
    let outerGain = try await search(["Outer", "Gain"])
    let innerGain = try await search(["Outer", "Inner", "Gain"])
    let inner = try await search(["Outer", "Inner"])
    XCTAssertEqual(rootGain, [self.rootGain.objectNumber])
    XCTAssertEqual(outerGain, [self.outerGain.objectNumber])
    XCTAssertEqual(innerGain, [self.innerGain.objectNumber])
    XCTAssertEqual(inner, [self.inner.objectNumber])
  }

  func testPathsAreRelativeToTheBlockSearched() async throws {
    let fromOuter = try await search(["Inner", "Gain"], from: outer)
    let gainOfOuter = try await search(["Gain"], from: outer)
    XCTAssertEqual(fromOuter, [innerGain.objectNumber])
    XCTAssertEqual(gainOfOuter, [outerGain.objectNumber])
  }

  func testMembersWithOneRoleAreAllFoundInOrder() async throws {
    let found = try await search(["Outer", "Twin"])
    XCTAssertEqual(found, twins.map(\.objectNumber))
  }

  func testAnObjectThatIsNotOwnableIsNamedByItsRoleAlone() async throws {
    // its role path is ["Plain"], so it is found by that from the root block, and the one
    // in Inner is not found by the path to Inner
    let fromRoot = try await search(["Plain"])
    let throughInner = try await search(["Outer", "Inner", "Plain"])
    XCTAssertEqual(fromRoot, [rootPlain.objectNumber])
    XCTAssertEqual(throughInner, [])
  }

  func testPathsThatNameNothing() async throws {
    let empty = try await search([])
    let missing = try await search(["Outer", "Nothing"])
    let tooDeep = try await search(["Outer", "Gain", "Gain"])
    let skipping = try await search(["Inner", "Gain"])
    // an empty path names nothing, the block searched included
    XCTAssertEqual(empty, [])
    XCTAssertEqual(missing, [])
    XCTAssertEqual(tooDeep, [])
    // a path starts at the block searched, so cannot skip a level
    XCTAssertEqual(skipping, [])
  }

  /// A manager has no label, but OCP.1 cannot leave out what a search asked for.
  func testAnObjectWithoutALabelIsFoundWithAnEmptyOne() async throws {
    let flags: OcaActionObjectSearchResultFlags = [.role, .label]
    let search = SwiftOCA.OcaBlock.FindActionObjectsByRoleParameters(
      searchName: "Manager",
      nameComparisonType: .contains,
      searchClassID: OcaClassID("1"),
      resultFlags: flags
    )
    let response = try await device.handleCommand(
      Ocp1Command(
        targetONo: OcaRootBlockONo,
        methodID: "3.17",
        parameters: OcaParameters(
          parameterCount: 4,
          parameterData: Ocp1Encoder().encode(search)
        )
      ),
      from: controller
    )
    var decoder = Ocp1Decoder()
    decoder.userInfo = [OcaObjectSearchResult.FlagsUserInfoKey: flags]
    let results = try decoder.decode(
      [OcaObjectSearchResult].self,
      from: response.parameters.parameterData
    )
    XCTAssertTrue(results.contains { $0.role == "SubscriptionManager" })
    XCTAssertEqual(Set(results.map(\.label)), [""])
  }
}
