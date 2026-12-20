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
import SwiftOCA

@OcaDeviceClass
open class OcaDeviceManager: OcaManager {
  override open class var classID: OcaClassID { OcaClassID("1.3.1") }
  override open class var classVersion: OcaClassVersionNumber { 3 }

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.1"),
    getMethodID: OcaMethodID("3.2"),
    ocp2GetName: "GUID",
    deprecated: .all
  )
  public var modelGUID = OcaModelGUID(
    reserved: 0,
    mfrCode: OcaOrganizationID((0, 0, 0)),
    modelCode: (0, 0, 0, 0)
  )

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.2"),
    getMethodID: OcaMethodID("3.3")
  )
  public var serialNumber = getPlatformUUID()

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.3"),
    getMethodID: OcaMethodID("3.6"),
    ocp2GetName: "Description",
    deprecated: .all
  )
  public var modelDescription = OcaModelDescription(
    manufacturer: "PADL",
    name: "SwiftOCA",
    version: "0.0"
  )

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.4"),
    getMethodID: OcaMethodID("3.4"),
    setMethodID: OcaMethodID("3.5"),
    ocp2GetName: "Name",
    ocp2SetName: "Name"
  )
  public var deviceName = ""

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.5"),
    getMethodID: OcaMethodID("3.1"),
    ocp2GetName: "OcaVersion"
  )
  public var ocaVersion: OcaUint16 = OcaProtocolVersion.aes70_2024.rawValue

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.6"),
    getMethodID: OcaMethodID("3.7"),
    setMethodID: OcaMethodID("3.8"),
    ocp2GetName: "Role",
    ocp2SetName: "Role"
  )
  public var deviceRole = ""

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.7"),
    getMethodID: OcaMethodID("3.9"),
    setMethodID: OcaMethodID("3.10"),
    ocp2GetName: "Code",
    ocp2SetName: "Code"
  )
  public var userInventoryCode = ""

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.8"),
    getMethodID: OcaMethodID("3.11"),
    setMethodID: OcaMethodID("3.12"),
    ocp2GetName: "Enabled",
    ocp2SetName: "Enabled",
    getMethodName: "GetEnabled",
    setMethodName: "SetEnabled",
    deprecated: [.getter, .setter]
  )
  public var controlEnabled = true

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.9"),
    getMethodID: OcaMethodID("3.13"),
    deprecated: .all
  )
  public var state = OcaDeviceState()

  @OcaDeviceProperty(propertyID: OcaPropertyID("3.10"), deprecated: .property)
  public var busy = false

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.11"),
    getMethodID: OcaMethodID("3.15")
  )
  public var resetCause = OcaResetCause.powerOn

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.12"),
    getMethodID: OcaMethodID("3.17"),
    setMethodID: OcaMethodID("3.18"),
    ocp2GetName: "Message",
    ocp2SetName: "Text"
  )
  public var message = ""

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.13"),
    getMethodID: OcaMethodID("3.19")
  )
  public var managers = OcaList<OcaManagerDescriptor>()

  func add(managerDescriptor: OcaManagerDescriptor) {
    guard !managers.contains(where: { $0.objectNumber == managerDescriptor.objectNumber })
    else { return }
    managers.append(managerDescriptor)
  }

  func removeManagerDescriptor(objectNumber: OcaONo) {
    managers.removeAll(where: { $0.objectNumber == objectNumber })
  }

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.14"),
    getMethodID: OcaMethodID("3.20"),
    ocp2GetName: "ID",
    deprecated: .all
  )
  public var deviceRevisionID = ""

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.15"),
    getMethodID: OcaMethodID("3.21")
  )
  public var manufacturer = OcaManufacturer()

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.16"),
    getMethodID: OcaMethodID("3.22")
  )
  public var product = OcaProduct()

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.17"),
    getMethodID: OcaMethodID("3.23"),
    ocp2GetName: "State"
  )
  public var operationalState = OcaDeviceOperationalState()

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.18"),
    getMethodID: OcaMethodID("3.24"),
    setMethodID: OcaMethodID("3.25"),
    ocp2GetName: "Enabled",
    ocp2SetName: "Enabled"
  )
  public var loggingEnabled = false

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.19"),
    getMethodID: OcaMethodID("3.26"),
    ocp2GetName: "ONo"
  )
  public var mostRecentPatchDatasetONo: OcaONo = OcaInvalidONo

  #if NonEmbeddedBuild
  var datasetFilter: OcaRoot.SerializationFilterFunction? = { object, propertyID, _ in
    precondition(object.objectNumber == OcaDeviceManagerONo)

    return (propertyID.defLevel, propertyID.propertyIndex) == (3, 4) ? .ok : .ignore // deviceName
  }

  public func set(datasetFilter: OcaRoot.SerializationFilterFunction?) {
    self.datasetFilter = datasetFilter
  }
  #endif

  /// Raw: the key is a 16-tuple in `SetResetKeyParameters`, which no `Codable` type
  /// stands for, so the parameters cannot be described.
  @OcaDeviceMethod("3.14", name: "SetResetKey")
  func setResetKey(_ command: Ocp1Command, from controller: any OcaController) async throws
    -> Ocp1Response
  {
    let parameters: SwiftOCA.OcaDeviceManager.SetResetKeyParameters = try decodeCommand(command)
    try await ensureWritable(by: controller, command: command)
    try await setResetKey(
      key: Data(parameters.keyBytes),
      address: parameters.address,
      from: controller
    )
    return Ocp1Response()
  }

  @OcaDeviceMethod(SwiftOCA.OcaDeviceManager.Methods.clearResetCause)
  func clearResetCause(from controller: any OcaController) {
    resetCause = .powerOn
  }

  #if NonEmbeddedBuild
  @OcaDeviceMethod(SwiftOCA.OcaDeviceManager.Methods.applyPatch)
  func applyPatch(oNo: OcaONo, from controller: any OcaController) async throws {
    try await applyPatch(datasetONo: oNo, controller: controller)
  }
  #endif

  /// Sets the key a Device Reset message has to carry, and the address it has to come from,
  /// empty for any. It is for the implementation to check that `controller` may do so.
  open func setResetKey(
    key: Data,
    address: OcaNetworkAddress,
    from controller: any OcaController
  ) async throws {
    // must be implemented by subclass
    throw Ocp1Error.status(.notImplemented)
  }

  /// A Device Reset message: returns the device to its state after power-up and deletes its
  /// initialization data. It is for the implementation to check `key`, and that `controller`
  /// is at the address, against those last given to `setResetKey(key:address:from:)`.
  open func reset(
    key: Data,
    from controller: any OcaController
  ) async throws {
    // must be implemented by subclass
    throw Ocp1Error.status(.notImplemented)
  }

  #if NonEmbeddedBuild
  open func applyPatch(
    datasetONo: OcaONo,
    controller: OcaController?,
    filter: DeserializationFilterFunction? = nil
  ) async throws {
    guard let storageProvider = await deviceDelegate?.datasetStorageProvider else {
      throw Ocp1Error.noDatasetStorageProvider
    }
    let dataset = try await storageProvider.resolve(
      targetONo: nil,
      datasetONo: datasetONo
    )
    try await dataset.applyPatch(to: self, controller: controller, filter: filter)
    mostRecentPatchDatasetONo = datasetONo
  }
  #endif

  public convenience init(deviceDelegate: OcaDevice? = nil) async throws {
    try await self.init(
      objectNumber: OcaDeviceManagerONo,
      role: "DeviceManager",
      deviceDelegate: deviceDelegate,
      addToRootBlock: false
    )
  }

}

private func getPlatformUUID() -> String {
  // IOKit is macOS-only: it is not a public framework on iOS/tvOS/watchOS, where
  // this failed to compile at all. Those platforms take the empty fallback.
  #if os(macOS)
  let platformExpertDevice = IOServiceMatching("IOPlatformExpertDevice")
  let platformExpert: io_service_t = IOServiceGetMatchingService(
    kIOMainPortDefault,
    platformExpertDevice
  )
  let serialNumberAsCFString = IORegistryEntryCreateCFProperty(
    platformExpert,
    kIOPlatformUUIDKey as CFString,
    kCFAllocatorDefault,
    0
  )
  IOObjectRelease(platformExpert)

  return serialNumberAsCFString?.takeRetainedValue() as! String
  #else
  ""
  #endif
}
