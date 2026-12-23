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

public extension OcaConnection {
  private func resolve<T: OcaRoot>(
    classIdentification: OcaClassIdentification,
    objectNumber: OcaONo,
    owner: OcaONo
  ) throws -> T {
    if let object = objects[objectNumber] as? T {
      // a proxy has the class version implemented here, not the device's, so compare only IDs
      let proxyClassID = object.objectIdentification.classIdentification.classID
      if proxyClassID == classIdentification.classID {
        return object
      }
      guard classIdentification.classID.isSubclass(of: proxyClassID) else {
        throw Ocp1Error.objectClassIsNotSubclass
      }
    }

    let object: T = try OcaClassRegistry.shared.assign(
      classIdentification: classIdentification,
      objectNumber: objectNumber
    )

    if owner != OcaInvalidONo, let object = object as? OcaOwnablePrivate {
      object._set(owner: owner)
    }
    add(object: object)
    return object
  }

  func resolve<T: OcaRoot>(
    object: OcaObjectIdentification,
    owner: OcaONo = OcaInvalidONo
  ) throws -> T {
    try resolve(
      classIdentification: object.classIdentification,
      objectNumber: object.oNo,
      owner: owner
    )
  }

  func resolve<T: OcaRoot>(cachedObject: OcaONo) -> T? {
    objects[cachedObject] as? T
  }

  func resolve<T: OcaRoot>(objectOfUnknownClass: OcaONo) async throws -> T {
    if let object: T = resolve(cachedObject: objectOfUnknownClass) {
      return object
    }

    let classIdentification =
      try await getClassIdentification(objectNumber: objectOfUnknownClass)

    // check if cache has possibly been updated since we suspended; if so, return cached value
    // instead
    if let object: T = resolve(cachedObject: objectOfUnknownClass) {
      return object
    }

    return try resolve(object: OcaObjectIdentification(
      oNo: objectOfUnknownClass,
      classIdentification: classIdentification
    ))
  }

  internal func add(object: some OcaRoot) {
    objects[object.objectNumber] = object
    object.connectionDelegate = self
  }

  internal func refreshDeviceTree() async throws {
    let members = try await rootBlock.resolveActionObjectsRecursive()
    await withTaskGroup(of: Void.self, returning: Void.self) { taskGroup in
      for member in members {
        taskGroup.addTask {
          // don't subscribe to role events because they are immutable, however do
          // retrieve the initial value
          _ = try? await member.memberObject.$role._getValue(
            member.memberObject,
            flags: [.returnCachedValue, .cacheValue]
          )
        }
      }
    }
  }

  internal func refreshCachedObjectProperties() async {
    await withTaskGroup(of: Void.self, returning: Void.self) { taskGroup in
      for object in objects {
        guard isConnected else {
          logger
            .trace(
              "\(self): refreshCachedObjectProperties: connection lost, cancelling remaining"
            )
          taskGroup.cancelAll()
          break
        }
        taskGroup.addTask {
          await object.value.refreshAllSubscribed()
        }
      }
    }
  }

  @_spi(SwiftOCAPrivate)
  func getClassIdentification(objectNumber: OcaONo) async throws -> OcaClassIdentification {
    guard objectNumber != OcaInvalidONo else { throw Ocp1Error.status(.badONo) }
    let proxy = OcaRoot(objectNumber: objectNumber)
    proxy.connectionDelegate = self
    return try await proxy.getClassIdentification()
  }
}
