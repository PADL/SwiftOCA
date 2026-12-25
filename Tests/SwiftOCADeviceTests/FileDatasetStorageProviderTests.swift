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

import Foundation
@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
@preconcurrency import XCTest

/// Reads and writes parts of a dataset that `provider` constructs, at its bounds and past them.
func checkPartBounds(provider: some OcaDatasetStorageProvider) async throws {
  let contents = Data("0123456789".utf8)
  let oNo = try await provider.construct(
    classID: SwiftOCADevice.OcaDataset.classID,
    targetONo: OcaRootBlockONo,
    datasetONo: nil,
    name: "parts",
    type: OcaParamDatasetMimeType,
    maxSize: .max,
    initialContents: .init(contents),
    controller: nil
  )
  let dataset = try await provider.resolve(targetONo: OcaRootBlockONo, datasetONo: oNo)

  let (_, readHandle) = try await dataset.openRead(lockState: .noLock, controller: nil)
  let parts: [(position: OcaUint64, partSize: OcaUint64, contents: String, complete: Bool)] = [
    (0, 4, "0123", false),
    (0, .max, "0123456789", true),
    (4, .max, "456789", true),
    (8, 4, "89", true),
    (10, 1, "", true),
  ]
  for part in parts {
    let (complete, blob) = try await dataset.read(
      handle: readHandle,
      position: part.position,
      partSize: part.partSize,
      controller: nil
    )
    XCTAssertEqual(Data(blob), Data(part.contents.utf8))
    XCTAssertEqual(complete, part.complete)
  }
  for position in [11, .max] as [OcaUint64] {
    do {
      _ = try await dataset.read(
        handle: readHandle,
        position: position,
        partSize: 2,
        controller: nil
      )
      XCTFail("expected datasetReadFailed")
    } catch let error as Ocp1Error {
      XCTAssertEqual(error, .datasetReadFailed)
    }
  }
  try await dataset.close(handle: readHandle, from: nil)

  let (_, writeHandle) = try await dataset.openWrite(lockState: .noLock, controller: nil)
  for position in [OcaUint64(Int.max), .max] {
    do {
      try await dataset.write(
        handle: writeHandle,
        position: position,
        part: .init(contents),
        from: nil
      )
      XCTFail("expected arrayOrDataTooBig")
    } catch let error as Ocp1Error {
      XCTAssertEqual(error, .arrayOrDataTooBig)
    }
  }
  try await dataset.close(handle: writeHandle, from: nil)
}

final class FileDatasetStorageProviderTests: XCTestCase {
  private var basePath: URL!

  override func setUp() async throws {
    basePath = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  override func tearDown() async throws {
    if let basePath {
      try? FileManager.default.removeItem(at: basePath)
    }
  }

  func testConstructAndResolve() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    _ = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    let json = Data("{\"key\":\"value\"}".utf8)
    let oNo = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: OcaRootBlockONo,
      datasetONo: nil,
      name: "test_dataset",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(json),
      controller: nil
    )

    let dataset = try await provider.resolve(targetONo: OcaRootBlockONo, datasetONo: oNo)
    XCTAssertEqual(dataset.objectNumber, oNo)
    await Task { @OcaDevice in
      XCTAssertEqual(dataset.name, "test_dataset")
      XCTAssertEqual(dataset.type, OcaParamDatasetMimeType)
      XCTAssertEqual(dataset.owner, OcaRootBlockONo)
    }.value
  }

  /// Characters a URL percent-encodes must reach the file system as they are.
  func testNamesAndBasePathWithSpaces() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath.appendingPathComponent("data sets"),
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    let contents = OcaLongBlob(Data("{\"key\":\"value\"}".utf8))
    let oNo = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: OcaRootBlockONo,
      datasetONo: nil,
      name: "Station ident 100%",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: contents,
      controller: nil
    )

    let files = try FileManager.default
      .contentsOfDirectory(atPath: basePath.path(percentEncoded: false) + "/data sets")
    XCTAssertEqual(files.count, 1)
    XCTAssertTrue(files[0].hasSuffix("$Station ident 100%.param.json.gz"), files[0])

    let dataset = try await provider.resolve(targetONo: OcaRootBlockONo, datasetONo: oNo)
    let (size, handle) = try await dataset.openRead(lockState: .noLock, controller: nil)
    XCTAssertEqual(size, OcaUint64(contents.count))
    try await dataset.close(handle: handle, from: nil)

    try await provider.delete(targetONo: OcaRootBlockONo, datasetONo: oNo)
    let remaining = try await provider.getDatasetObjects(targetONo: nil)
    XCTAssertEqual(remaining.count, 0)
  }

  func testResolveWithNilTarget() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    _ = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    let oNo = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: OcaRootBlockONo,
      datasetONo: nil,
      name: "resolve_nil_target",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(),
      controller: nil
    )

    let dataset = try await provider.resolve(targetONo: nil, datasetONo: oNo)
    XCTAssertEqual(dataset.objectNumber, oNo)
  }

  func testGetDatasetObjects() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    _ = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    let targetA: OcaONo = 10001
    let targetB: OcaONo = 10002

    _ = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: targetA,
      datasetONo: nil,
      name: "ds_a",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(),
      controller: nil
    )

    _ = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: targetB,
      datasetONo: nil,
      name: "ds_b",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(),
      controller: nil
    )

    let allDatasets = try await provider.getDatasetObjects(targetONo: nil)
    XCTAssertEqual(allDatasets.count, 2)

    let datasetsForA = try await provider.getDatasetObjects(targetONo: targetA)
    XCTAssertEqual(datasetsForA.count, 1)
    await Task { @OcaDevice in
      XCTAssertEqual(datasetsForA.first?.name, "ds_a")
    }.value
  }

  func testFindByName() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    _ = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    _ = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: OcaRootBlockONo,
      datasetONo: nil,
      name: "Alpha",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(),
      controller: nil
    )

    _ = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: OcaRootBlockONo,
      datasetONo: nil,
      name: "AlphaBeta",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(),
      controller: nil
    )

    let exact = try await provider.find(
      targetONo: nil,
      name: "Alpha",
      nameComparisonType: .exact
    )
    XCTAssertEqual(exact.count, 1)

    let prefix = try await provider.find(
      targetONo: nil,
      name: "Alpha",
      nameComparisonType: .substring
    )
    XCTAssertEqual(prefix.count, 2)

    let caseInsensitive = try await provider.find(
      targetONo: nil,
      name: "alpha",
      nameComparisonType: .exactCaseInsensitive
    )
    XCTAssertEqual(caseInsensitive.count, 1)
  }

  func testReadWriteRoundTrip() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    _ = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    let jsonString = "{\"hello\":\"world\"}"
    let jsonData = Data(jsonString.utf8)

    let oNo = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: OcaRootBlockONo,
      datasetONo: nil,
      name: "rw_test",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(jsonData),
      controller: nil
    )

    let dataset = try await provider.resolve(targetONo: OcaRootBlockONo, datasetONo: oNo)

    let (size, readHandle) = try await dataset.openRead(lockState: .noLock, controller: nil)
    XCTAssertEqual(size, OcaUint64(jsonData.count))
    let (complete, blob) = try await dataset.read(
      handle: readHandle,
      position: 0,
      partSize: size,
      controller: nil
    )
    XCTAssertTrue(complete)
    XCTAssertEqual(Data(blob), jsonData)
    try await dataset.close(handle: readHandle, from: nil)

    let newJsonString = "{\"updated\":true}"
    let newJsonData = Data(newJsonString.utf8)

    let (_, writeHandle) = try await dataset.openWrite(lockState: .noLock, controller: nil)
    try await dataset.write(
      handle: writeHandle,
      position: 0,
      part: .init(newJsonData),
      from: nil
    )
    try await dataset.close(handle: writeHandle, from: nil)

    let (size2, readHandle2) = try await dataset.openRead(lockState: .noLock, controller: nil)
    XCTAssertEqual(size2, OcaUint64(newJsonData.count))
    let (complete2, blob2) = try await dataset.read(
      handle: readHandle2,
      position: 0,
      partSize: size2,
      controller: nil
    )
    XCTAssertTrue(complete2)
    XCTAssertEqual(Data(blob2), newJsonData)
    try await dataset.close(handle: readHandle2, from: nil)
  }

  func testDelete() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    _ = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    let oNo = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: OcaRootBlockONo,
      datasetONo: nil,
      name: "to_delete",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(),
      controller: nil
    )

    try await provider.delete(targetONo: OcaRootBlockONo, datasetONo: oNo)

    do {
      _ = try await provider.resolve(targetONo: OcaRootBlockONo, datasetONo: oNo)
      XCTFail("Expected unknownDataset error")
    } catch let error as Ocp1Error {
      XCTAssertEqual(error, .unknownDataset)
    }
  }

  func testDuplicate() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    _ = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    let jsonData = Data("{\"dup\":\"test\"}".utf8)
    let oldONo = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: OcaRootBlockONo,
      datasetONo: nil,
      name: "original",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(jsonData),
      controller: nil
    )

    let newTargetONo: OcaONo = 10001
    let newONo = try await provider.duplicate(
      oldDatasetONo: oldONo,
      oldTargetONo: OcaRootBlockONo,
      newDatasetONo: nil,
      newTargetONo: newTargetONo,
      newName: "copy",
      newMaxSize: .max,
      controller: nil
    )

    XCTAssertNotEqual(oldONo, newONo)

    let newDataset = try await provider.resolve(targetONo: newTargetONo, datasetONo: newONo)
    await Task { @OcaDevice in
      XCTAssertEqual(newDataset.name, "copy")
      XCTAssertEqual(newDataset.owner, newTargetONo)
    }.value

    let (size, handle) = try await newDataset.openRead(lockState: .noLock, controller: nil)
    let (_, blob) = try await newDataset.read(
      handle: handle,
      position: 0,
      partSize: size,
      controller: nil
    )
    try await newDataset.close(handle: handle, from: nil)
    XCTAssertEqual(Data(blob), jsonData)
  }

  func testONoAllocation() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    _ = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      validDatasetONos: 0x10000...0x10002,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    let oNo1 = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: OcaRootBlockONo,
      datasetONo: nil,
      name: "ds1",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(),
      controller: nil
    )

    let oNo2 = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: OcaRootBlockONo,
      datasetONo: nil,
      name: "ds2",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(),
      controller: nil
    )

    let oNo3 = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: OcaRootBlockONo,
      datasetONo: nil,
      name: "ds3",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(),
      controller: nil
    )

    let allocatedONos: Set<OcaONo> = [oNo1, oNo2, oNo3]
    XCTAssertEqual(allocatedONos.count, 3)

    do {
      _ = try await provider.construct(
        classID: SwiftOCADevice.OcaDataset.classID,
        targetONo: OcaRootBlockONo,
        datasetONo: nil,
        name: "ds4",
        type: OcaParamDatasetMimeType,
        maxSize: .max,
        initialContents: .init(),
        controller: nil
      )
      XCTFail("Expected invalidDatasetONo error")
    } catch let error as Ocp1Error {
      XCTAssertEqual(error, .invalidDatasetONo)
    }
  }

  func testEndToEndParamDataset() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let endpoint = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    let connection = await OcaLocalConnection(endpoint)
    let endpointTask = Task { try? await endpoint.run() }
    try await connection.connect()

    let testDataset = try await connection.rootBlock.constructDataset(
      classID: SwiftOCA.OcaDataset.classID,
      name: "e2e_test",
      type: OcaParamDatasetMimeType,
      maxSize: 1024,
      initialContents: .init()
    )
    try await connection.rootBlock.storeCurrentParameterData(oNo: testDataset)
    try await device.deregister(objectNumber: testDataset)
    try await connection.rootBlock.applyParamDataset(oNo: testDataset)

    try await connection.disconnect()
    endpointTask.cancel()
  }

  func testGetDatasetSizesIsAnsweredOverTheWire() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let endpoint = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      maxDatasetSize: 1024,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    let connection = await OcaLocalConnection(endpoint)
    let endpointTask = Task { try? await endpoint.run() }
    try await connection.connect()

    let contents = Data("{\"hello\":\"world\"}".utf8)
    let oNo = try await connection.rootBlock.constructDataset(
      classID: SwiftOCA.OcaDataset.classID,
      name: "sizes_test",
      type: OcaParamDatasetMimeType,
      maxSize: 1024,
      initialContents: .init(contents)
    )
    let dataset: SwiftOCA.OcaDataset = try await connection.resolve(
      object: OcaObjectIdentification(
        oNo: oNo,
        classIdentification: SwiftOCA.OcaDataset.classIdentification
      )
    )
    let sizes = try await dataset.getDatasetSizes()
    XCTAssertEqual(sizes.currentSize, OcaUint64(contents.count))
    XCTAssertEqual(sizes.maxSize, 1024)

    try await connection.disconnect()
    endpointTask.cancel()
  }

  func testEndToEndPatchDataset() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let endpoint = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    let connection = await OcaLocalConnection(endpoint)
    let endpointTask = Task { try? await endpoint.run() }
    try await connection.connect()

    let paramDataset = try await connection.rootBlock.constructDataset(
      classID: SwiftOCA.OcaDataset.classID,
      name: "param_for_patch",
      type: OcaParamDatasetMimeType,
      maxSize: 1024,
      initialContents: .init()
    )
    try await connection.rootBlock.storeCurrentParameterData(oNo: paramDataset)

    let deviceManager = await device.deviceManager!
    let patchONo = try await deviceManager.storePatch(
      patchDatasetONo: nil,
      name: "file_patch",
      paramDatasetONos: [paramDataset],
      controller: nil,
      createIfAbsent: true
    )
    try await deviceManager.applyPatch(datasetONo: patchONo, controller: nil)

    try await connection.disconnect()
    endpointTask.cancel()
  }

  @OcaDevice
  func testAPatchHoldsTheDatasetsOfABlockOfOneClass() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let provider = try OcaFileDatasetStorageProvider(basePath: basePath, deviceDelegate: device)
    await device.setDatasetStorageProvider(provider)

    let block = try await SwiftOCADevice.OcaBlock<SwiftOCADevice.OcaGain>(
      objectNumber: 10000, role: "Gains", deviceDelegate: device
    )
    let gain = try await SwiftOCADevice.OcaGain(
      objectNumber: 10001, role: "Gain", deviceDelegate: device, addToRootBlock: false
    )
    try await block.add(actionObject: gain)
    gain.gain = OcaBoundedPropertyValue(value: -6, in: -60...10)

    let datasetONo = try await provider.construct(
      classID: SwiftOCADevice.OcaDataset.classID,
      targetONo: block.objectNumber,
      datasetONo: nil,
      name: "gains",
      type: OcaParamDatasetMimeType,
      maxSize: .max,
      initialContents: .init(),
      controller: nil
    )
    let registeredManager = await device.deviceManager
    let deviceManager = try XCTUnwrap(registeredManager)
    let patchONo = try await deviceManager.storePatch(
      patchDatasetONo: nil,
      name: "patch",
      paramDatasetONos: [datasetONo],
      controller: nil,
      createIfAbsent: true
    )

    gain.gain.value = 0
    try await deviceManager.applyPatch(datasetONo: patchONo, controller: nil)
    XCTAssertEqual(gain.gain.value, -6)
  }

  func testReadAndWritePartBounds() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    let provider = try OcaFileDatasetStorageProvider(basePath: basePath, deviceDelegate: device)
    try await checkPartBounds(provider: provider)
  }

  func testMaxDatasetSize() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    _ = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      maxDatasetSize: 16,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    func construct(_ name: String, size: Int) async throws -> OcaONo {
      try await provider.construct(
        classID: SwiftOCADevice.OcaDataset.classID,
        targetONo: OcaRootBlockONo,
        datasetONo: nil,
        name: name,
        type: OcaParamDatasetMimeType,
        maxSize: .max,
        initialContents: .init(repeating: 0x20, count: size),
        controller: nil
      )
    }

    // initial contents over the limit are rejected without creating a dataset
    do {
      _ = try await construct("too_big", size: 17)
      XCTFail("expected arrayOrDataTooBig")
    } catch let error as Ocp1Error {
      XCTAssertEqual(error, .arrayOrDataTooBig)
    }
    let afterReject = try await provider.getDatasetObjects(targetONo: nil)
    XCTAssertTrue(afterReject.isEmpty)

    // at the limit is accepted, and the dataset reports the limit as its maxSize
    let oNo = try await construct("fits", size: 16)
    let dataset = try await provider.resolve(targetONo: OcaRootBlockONo, datasetONo: oNo)
    let maxSize = await Task { @OcaDevice in dataset.maxSize }.value
    XCTAssertEqual(maxSize, 16)

    // writes past the limit are rejected
    let (writeMaxSize, handle) = try await dataset.openWrite(lockState: .noLock, controller: nil)
    XCTAssertEqual(writeMaxSize, 16)
    do {
      try await dataset.write(
        handle: handle,
        position: 8,
        part: .init(repeating: 0x20, count: 9),
        from: nil
      )
      XCTFail("expected arrayOrDataTooBig")
    } catch let error as Ocp1Error {
      XCTAssertEqual(error, .arrayOrDataTooBig)
    }
    try await dataset.close(handle: handle, from: nil)
  }

  func testMaxTotalSize() async throws {
    let device = OcaDevice()
    try await device.initializeDefaultObjects()
    _ = try await OcaLocalDeviceEndpoint(device: device)

    let provider = try OcaFileDatasetStorageProvider(
      basePath: basePath,
      maxTotalSize: 32,
      deviceDelegate: device
    )
    await device.setDatasetStorageProvider(provider)

    func construct(_ name: String, size: Int) async throws -> OcaONo {
      try await provider.construct(
        classID: SwiftOCADevice.OcaDataset.classID,
        targetONo: OcaRootBlockONo,
        datasetONo: nil,
        name: name,
        type: OcaParamDatasetMimeType,
        maxSize: .max,
        initialContents: .init(repeating: 0x20, count: size),
        controller: nil
      )
    }

    let oNo = try await construct("first", size: 20)

    // a second dataset that would take the total past the cap is rejected
    do {
      _ = try await construct("second", size: 20)
      XCTFail("expected arrayOrDataTooBig")
    } catch let error as Ocp1Error {
      XCTAssertEqual(error, .arrayOrDataTooBig)
    }
    let datasets = try await provider.getDatasetObjects(targetONo: nil)
    XCTAssertEqual(datasets.count, 1)

    // growing the first dataset past the cap is rejected; up to it is accepted
    let dataset = try await provider.resolve(targetONo: OcaRootBlockONo, datasetONo: oNo)
    let (_, handle) = try await dataset.openWrite(lockState: .noLock, controller: nil)
    try await dataset.write(
      handle: handle,
      position: 0,
      part: .init(repeating: 0x20, count: 32),
      from: nil
    )
    do {
      try await dataset.write(
        handle: handle,
        position: 32,
        part: .init(repeating: 0x20, count: 1),
        from: nil
      )
      XCTFail("expected arrayOrDataTooBig")
    } catch let error as Ocp1Error {
      XCTAssertEqual(error, .arrayOrDataTooBig)
    }
    try await dataset.close(handle: handle, from: nil)
  }
}

#endif
