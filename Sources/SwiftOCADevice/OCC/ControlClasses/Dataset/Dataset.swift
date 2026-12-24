//
// Copyright (c) 2025 PADL Software Pty Ltd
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

#if NonEmbeddedBuild

@_spi(SwiftOCAPrivate)
import SwiftOCA

@OcaDeviceClass
open class OcaDataset: OcaRoot, @unchecked
Sendable {
  override open class var classID: OcaClassID { OcaClassID("1.5") }
  override open class var classVersion: OcaClassVersionNumber { 1 }

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("2.1"),
    getMethodID: OcaMethodID("2.7")
  )
  public var owner: OcaONo = OcaInvalidONo

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("2.2"),
    getMethodID: OcaMethodID("2.8"),
    setMethodID: OcaMethodID("2.9")
  )
  public var name: OcaString = ""

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("2.3"),
    getMethodID: OcaMethodID("2.10"),
    setMethodID: OcaMethodID("2.11")
  )
  public var type = OcaMimeType()

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("2.4"),
    getMethodID: OcaMethodID("2.12"),
    setMethodID: OcaMethodID("2.13")
  )
  public var readOnly: OcaBoolean = false

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("2.5"),
    getMethodID: OcaMethodID("2.14"),
    ocp2GetName: "Time"
  )
  public var lastModificationTime = OcaTime()

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("2.6")
  )
  public var maxSize: OcaUint64 = 0

  public init(
    owner: OcaONo,
    name: OcaString,
    type: OcaMimeType,
    readOnly: OcaBoolean = false,
    lastModificationTime: OcaTime = .now,
    maxSize: OcaUint64 = .max,
    objectNumber: OcaONo,
    lockable: OcaBoolean = true,
    role: OcaString? = nil,
    deviceDelegate: OcaDevice? = nil,
    addToRootBlock: Bool = false
  ) async throws {
    self.owner = owner
    self.name = name
    self.type = type
    self.readOnly = readOnly
    self.lastModificationTime = lastModificationTime
    self.maxSize = maxSize

    try await super.init(
      objectNumber: objectNumber,
      lockable: lockable,
      role: role ?? "Dataset@\(name)",
      deviceDelegate: deviceDelegate,
      addToRootBlock: addToRootBlock
    )
  }

  public required nonisolated init(from decoder: Decoder) throws {
    throw DecodingError.objectNotDecodable(decoder)
  }

  public required init(
    objectNumber: OcaONo? = nil,
    lockable: OcaBoolean = true,
    role: OcaString? = nil,
    deviceDelegate: OcaDevice? = nil,
    addToRootBlock: Bool = true
  ) async throws {
    try await super.init(
      objectNumber: objectNumber,
      lockable: lockable,
      role: role,
      deviceDelegate: deviceDelegate,
      addToRootBlock: addToRootBlock
    )
  }

  /// How much there is to read of a part, whose position and size may be any that a controller
  /// thinks of, in a dataset of `size` bytes.
  func count(ofPartAt position: OcaUint64, partSize: OcaUint64, in size: OcaUint64) throws -> Int {
    guard position <= size else {
      throw Ocp1Error.datasetReadFailed
    }
    return Int(min(partSize, size - position))
  }

  /// Refuses a part that would end past `maxSize`, or past any offset that a file can have.
  func ensureFits(part: OcaLongBlob, at position: OcaUint64) throws {
    let (end, overflow) = position.addingReportingOverflow(OcaUint64(part.count))
    guard !overflow, end <= min(maxSize, OcaUint64(Int.max)) else {
      throw Ocp1Error.arrayOrDataTooBig
    }
  }

  private var _nextIOSessionHandle: OcaIOSessionHandle = 1

  private struct IOSession {
    static let MaxIOSessionHandlesPerController = 10

    let handle: OcaIOSessionHandle
    let controllerID: OcaController.ID?
    let userData: Any

    init(controller: OcaController?, handle: OcaIOSessionHandle, userData: Any) {
      controllerID = controller?.id
      self.handle = handle
      self.userData = userData
    }
  }

  private var _ioSessions = [OcaIOSessionHandle: IOSession]()

  private func _ioSessionCount(for controller: OcaController) -> Int {
    _ioSessions.values.filter { $0.controllerID == controller.id }.count
  }

  public func allocateIOSessionHandle(
    with userData: some Any,
    controller: OcaController?
  ) throws -> OcaIOSessionHandle {
    if let controller,
       _ioSessionCount(for: controller) >= IOSession.MaxIOSessionHandlesPerController
    {
      throw Ocp1Error.status(.outOfMemory)
    }

    _nextIOSessionHandle += 1
    let session = IOSession(
      controller: controller,
      handle: _nextIOSessionHandle,
      userData: userData
    )
    _ioSessions[_nextIOSessionHandle] = session
    return _nextIOSessionHandle
  }

  public func releaseIOSessionHandle(
    _ handle: OcaIOSessionHandle,
    controller: OcaController?
  ) throws {
    guard let index = _ioSessions.index(forKey: handle) else {
      throw Ocp1Error.invalidHandle
    }
    if let controller {
      guard _ioSessions[index].value.controllerID == controller.id else {
        throw Ocp1Error.status(.permissionDenied)
      }
    }
    _ioSessions.remove(at: index)
  }

  func expireIOSessionHandles(controller: OcaController) async {
    for handle in _ioSessions.filter({ $1.controllerID == controller.id }) {
      try? await close(handle: handle.key, from: controller)
      _ioSessions[handle.key] = nil
    }
  }

  public func resolveIOSessionHandle<T>(
    _ handle: OcaIOSessionHandle,
    controller: OcaController?
  ) throws -> T {
    guard let session = _ioSessions[handle] else {
      throw Ocp1Error.invalidHandle
    }

    if let controller {
      guard session.controllerID == controller.id else {
        throw Ocp1Error.status(.permissionDenied)
      }
    }

    guard let userData = session.userData as? T else {
      throw Ocp1Error.datasetMimeTypeMismatch
    }

    return userData
  }

  open func openRead(
    lockState: OcaLockState,
    controller: OcaController?
  ) async throws -> (OcaUint64, OcaIOSessionHandle) {
    throw Ocp1Error.status(.notImplemented)
  }

  open func openWrite(
    lockState: OcaLockState,
    controller: OcaController?
  ) async throws -> (OcaUint64, OcaIOSessionHandle) {
    throw Ocp1Error.status(.notImplemented)
  }

  @OcaDeviceMethod(SwiftOCA.OcaDataset.Methods.close)
  open func close(handle: OcaIOSessionHandle, from controller: OcaController?) async throws {
    throw Ocp1Error.status(.notImplemented)
  }

  open func read(
    handle: OcaIOSessionHandle,
    position: OcaUint64,
    partSize: OcaUint64,
    controller: OcaController?
  ) async throws -> (OcaBoolean, OcaLongBlob) {
    throw Ocp1Error.status(.notImplemented)
  }

  @OcaDeviceMethod(SwiftOCA.OcaDataset.Methods.write)
  open func write(
    handle: OcaIOSessionHandle,
    position: OcaUint64,
    part: OcaLongBlob,
    from controller: OcaController?
  ) async throws {
    throw Ocp1Error.status(.notImplemented)
  }

  @OcaDeviceMethod(SwiftOCA.OcaDataset.Methods.clear)
  open func clear(handle: OcaIOSessionHandle, from controller: OcaController?) async throws {
    throw Ocp1Error.status(.notImplemented)
  }

  open func getDataSetSizes() async throws -> (OcaUint64, OcaUint64) {
    throw Ocp1Error.status(.notImplemented)
  }

  @OcaDeviceMethod(SwiftOCA.OcaDataset.Methods.getDatasetSizes, access: .read)
  func getDatasetSizes(from controller: any OcaController) async throws
    -> SwiftOCA.OcaDataset.GetDataSetSizesParameters
  {
    let (currentSize, maxSize) = try await getDataSetSizes()
    return .init(currentSize: currentSize, maxSize: maxSize)
  }

  @OcaDeviceMethod(SwiftOCA.OcaDataset.Methods.openRead, access: .read)
  func openRead(requestedLockState: OcaLockState, from controller: any OcaController) async throws
    -> SwiftOCA.OcaDataset.OpenReadParameters
  {
    let (datasetSize, handle) = try await openRead(
      lockState: requestedLockState,
      controller: controller
    )
    return .init(datasetSize: datasetSize, handle: handle)
  }

  @OcaDeviceMethod(SwiftOCA.OcaDataset.Methods.openWrite)
  func openWrite(requestedLockState: OcaLockState, from controller: any OcaController) async throws
    -> SwiftOCA.OcaDataset.OpenWriteParameters
  {
    let (maxPartSize, handle) = try await openWrite(
      lockState: requestedLockState,
      controller: controller
    )
    return .init(maxPartSize: maxPartSize, handle: handle)
  }

  @OcaDeviceMethod(SwiftOCA.OcaDataset.Methods.read, access: .read)
  func read(
    handle: OcaIOSessionHandle,
    position: OcaUint64,
    partSize: OcaUint64,
    from controller: any OcaController
  ) async throws -> SwiftOCA.OcaDataset.ReadResultParameters {
    let (endOfData, part) = try await read(
      handle: handle,
      position: position,
      partSize: partSize,
      controller: controller
    )
    return .init(endOfData: endOfData, part: part)
  }
}

extension OcaDataset {
  var isParamDataset: Bool {
    type == OcaParamDatasetMimeType
  }

  func applyParameters(to object: OcaBlock<some OcaRoot>, controller: OcaController?) async throws {
    guard isParamDataset else {
      throw Ocp1Error.datasetMimeTypeMismatch
    }

    let (size, handle) = try await openRead(lockState: .noLock, controller: controller)
    let (complete, blob) = try await read(
      handle: handle,
      position: 0,
      partSize: size,
      controller: controller
    )
    guard complete else {
      throw Ocp1Error.arrayOrDataTooBig // we assume we can read it in one call
    }

    guard owner == object.objectNumber else {
      throw Ocp1Error.datasetTargetMismatch
    }
    try await object.applyParameterData(data: blob, from: controller)
    try await close(handle: handle, from: controller)
  }

  func storeParameters(object: OcaBlock<some OcaRoot>, controller: OcaController?) async throws {
    #if NonEmbeddedBuild
    guard isParamDataset else {
      throw Ocp1Error.datasetMimeTypeMismatch
    }

    let compress = self is OcaCompressibleDataset
    let blob: OcaLongBlob = try await object.serializeParameterDataset(compress: compress)
    let (_, handle) = try await openWrite(lockState: .noLock, controller: controller)
    try await write(handle: handle, position: 0, part: blob, from: controller)
    try await close(handle: handle, from: controller)
    #else
    throw Ocp1Error.status(.notImplemented)
    #endif
  }
}

protocol OcaCompressibleDataset: OcaDataset {}

extension OcaDataset {
  var isPatchDataset: Bool {
    type == OcaPatchDatasetMimeType
  }

  func applyPatch(
    to deviceManager: OcaDeviceManager,
    controller: OcaController?,
    filter: OcaRoot.DeserializationFilterFunction? = nil
  ) async throws {
    guard isPatchDataset else {
      throw Ocp1Error.datasetMimeTypeMismatch
    }

    let (size, handle) = try await openRead(lockState: .noLock, controller: controller)
    let (complete, blob) = try await read(
      handle: handle,
      position: 0,
      partSize: size,
      controller: controller
    )
    guard complete else {
      throw Ocp1Error.arrayOrDataTooBig // we assume we can read it in one call
    }

    guard owner == deviceManager.objectNumber else {
      throw Ocp1Error.datasetTargetMismatch
    }
    try await deviceManager.deserializePatchDataset(blob, filter: filter)
    try await close(handle: handle, from: controller)
  }

  func storePatch(
    paramDatasetONos: Set<OcaONo>,
    deviceManager: OcaDeviceManager,
    controller: OcaController?
  ) async throws {
    guard isPatchDataset else {
      throw Ocp1Error.datasetMimeTypeMismatch
    }

    let compress = self is OcaCompressibleDataset
    let blob: OcaLongBlob = try await deviceManager
      .serializePatchDataset(paramDatasetONos: paramDatasetONos, compress: compress)
    let (_, handle) = try await openWrite(lockState: .noLock, controller: controller)
    try await write(handle: handle, position: 0, part: blob, from: controller)
    try await close(handle: handle, from: controller)
  }
}
#endif
