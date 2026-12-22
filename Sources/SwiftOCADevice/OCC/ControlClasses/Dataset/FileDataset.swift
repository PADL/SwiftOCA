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
import SwiftOCA
#if canImport(IORing)
#if swift(>=6.0)
import IORing
internal import IORingUtils
#else
import IORing
@_implementationOnly import IORingUtils
#endif
import struct SystemPackage.Errno
import struct SystemPackage.FileDescriptor
import struct SystemPackage.FilePath
import struct SystemPackage.FilePermissions
#endif

extension OcaMimeType {
  var fileExtension: String {
    get throws {
      switch self {
      case OcaParamDatasetMimeType:
        return ".param.json.gz"
      case OcaPatchDatasetMimeType:
        return ".patch.json.gz"
      default:
        throw Ocp1Error.unknownDatasetMimeType
      }
    }
  }

  init(filePath: String) throws {
    if filePath.hasSuffix(".param.json.gz") {
      self = OcaParamDatasetMimeType
    } else if filePath.hasSuffix(".patch.json.gz") {
      self = OcaPatchDatasetMimeType
    } else {
      throw Ocp1Error.unknownDatasetMimeType
    }
  }
}

/// Bytes used by the dataset files in `basePath`, not counting the file at `excluding`.
func fileDatasetUsage(at basePath: URL, excluding: URL? = nil) throws -> OcaUint64 {
  let excludedPath = excluding?.standardizedFileURL.path()
  return try FileManager.default
    .contentsOfDirectory(at: basePath, includingPropertiesForKeys: [.fileSizeKey])
    .filter { $0.standardizedFileURL.path() != excludedPath }
    .reduce(0) { $0 + OcaUint64(try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
}

struct OcaFileDatasetDirEntry: Hashable, CustomStringConvertible {
  static func == (lhs: OcaFileDatasetDirEntry, rhs: OcaFileDatasetDirEntry) -> Bool {
    try! lhs.absolutePath == rhs.absolutePath
  }

  let basePath: URL
  let oNo: OcaONo
  let target: OcaONo
  let name: String
  let mimeType: OcaMimeType

  var description: String {
    try! String(describing: url)
  }

  static func list(at basePath: URL) throws -> Set<Self> {
    let fileManager = FileManager.default
    var entries = Set<Self>()

    for path in try fileManager.contentsOfDirectory(at: basePath, includingPropertiesForKeys: nil) {
      if let entry = try? Self(at: path) { entries.insert(entry) }
    }

    return entries
  }

  init(basePath: URL, oNo: OcaONo, target: OcaONo, name: String, mimeType: OcaMimeType) throws {
    guard !name.contains("$") else {
      throw Ocp1Error.invalidDatasetName
    }

    self.basePath = basePath
    self.oNo = oNo
    self.target = target
    self.name = name
    self.mimeType = mimeType
  }

  init(at url: URL) throws {
    guard url.isFileURL else {
      throw Ocp1Error.invalidDatasetName
    }
    try self.init(atPath: url.lastPathComponent, relativeTo: url.deletingLastPathComponent())
  }

  init(atPath path: String, relativeTo basePath: URL) throws {
    let mimeType = try OcaMimeType(filePath: path)

    let components = path.split(separator: "$", maxSplits: 3)
    guard components.count == 3 else {
      throw Ocp1Error.invalidDatasetName
    }

    guard let oNo = OcaONo(components[0], radix: 16),
          let target = OcaONo(components[1], radix: 16)
    else {
      throw Ocp1Error.invalidDatasetName
    }

    let name = try components[2].dropLast(mimeType.fileExtension.count)

    try self.init(
      basePath: basePath,
      oNo: oNo,
      target: target,
      name: String(name),
      mimeType: mimeType
    )
  }

  var url: URL {
    get throws {
      try basePath.appending(path: relativePath)
    }
  }

  var absolutePath: String {
    get throws {
      guard let absolutePath = try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
      else {
        return try url.path(percentEncoded: false)
      }
      return absolutePath
    }
  }

  var attributes: [FileAttributeKey: Any] {
    get throws {
      try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
    }
  }

  var lastModificationTime: OcaTime {
    guard let time = try? (attributes[.modificationDate] as? Date) else {
      return .init()
    }
    return time.ocaTime
  }

  var size: OcaUint64 {
    guard let size = try? attributes[.size] as? NSNumber else {
      return 0
    }
    return size.uint64Value
  }

  var relativePath: String {
    get throws {
      let oNoString = oNo.hexString(width: 8)
      let targetString = target.hexString(width: 8)

      return try "\(oNoString)$\(targetString)$\(name)\(mimeType.fileExtension)"
    }
  }
}

final class OcaFileDataset: OcaDataset, OcaCompressibleDataset, @unchecked Sendable {
  #if canImport(IORing)
  typealias IOSessionHandle = FileDescriptor
  #else
  typealias IOSessionHandle = FileHandle
  #endif

  let basePath: URL
  /// largest the dataset files in `basePath` may grow to together, in bytes; nil for no limit
  let maxTotalSize: OcaUint64?

  private init(
    basePath: URL,
    owner: OcaONo,
    name: OcaString,
    type: OcaMimeType,
    readOnly: OcaBoolean,
    lastModificationTime: OcaTime = .now,
    maxSize: OcaUint64 = .max,
    maxTotalSize: OcaUint64? = nil,
    objectNumber: OcaONo,
    lockable: OcaBoolean = true,
    role: OcaString,
    deviceDelegate: OcaDevice? = nil
  ) async throws {
    self.basePath = basePath
    self.maxTotalSize = maxTotalSize
    try await super.init(
      owner: owner,
      name: name,
      type: type,
      readOnly: readOnly,
      lastModificationTime: lastModificationTime,
      maxSize: maxSize,
      objectNumber: objectNumber,
      lockable: lockable,
      role: role,
      deviceDelegate: deviceDelegate,
      addToRootBlock: false
    )
  }

  convenience init(
    dirEntry: OcaFileDatasetDirEntry,
    maxSize: OcaUint64 = .max,
    maxTotalSize: OcaUint64? = nil,
    deviceDelegate: OcaDevice? = nil
  ) async throws {
    try await self.init(
      basePath: dirEntry.basePath,
      owner: dirEntry.target,
      name: dirEntry.name,
      type: dirEntry.mimeType,
      readOnly: false,
      lastModificationTime: dirEntry.lastModificationTime,
      maxSize: maxSize,
      maxTotalSize: maxTotalSize,
      objectNumber: dirEntry.oNo,
      role: "FileDataset@\(dirEntry)",
      deviceDelegate: deviceDelegate
    )
  }

  required nonisolated init(from decoder: Decoder) throws {
    throw DecodingError.objectNotDecodable(decoder)
  }

  required init(
    objectNumber: OcaONo? = nil,
    lockable: OcaBoolean = true,
    role: OcaString? = nil,
    deviceDelegate: OcaDevice? = nil,
    addToRootBlock: Bool = true
  ) async throws {
    fatalError("not supported")
  }

  var dirEntry: OcaFileDatasetDirEntry {
    get throws {
      try OcaFileDatasetDirEntry(
        basePath: basePath,
        oNo: objectNumber,
        target: owner,
        name: name,
        mimeType: type
      )
    }
  }

  override func openRead(
    lockState: OcaLockState,
    controller: OcaController?
  ) async throws -> (OcaUint64, OcaIOSessionHandle) {
    let dirEntry = try dirEntry
    #if canImport(IORing)
    let fileHandle = try FileDescriptor.open(FilePath(dirEntry.absolutePath), .readOnly)
    #else
    let fileHandle = try FileHandle(forReadingFrom: dirEntry.url)
    #endif
    let handle = try allocateIOSessionHandle(with: fileHandle, controller: controller)
    return (dirEntry.size, handle)
  }

  override func openWrite(
    lockState: OcaLockState,
    controller: OcaController?
  ) async throws -> (OcaUint64, OcaIOSessionHandle) {
    let dirEntry = try dirEntry
    #if canImport(IORing)
    let fileHandle = try FileDescriptor.open(
      FilePath(dirEntry.absolutePath),
      .writeOnly,
      options: [.create, .truncate],
      permissions: [.ownerReadWrite, .groupRead, .otherRead]
    )
    #else
    // FileHandle's open below reports a file that could not be made
    _ = try FileManager.default.createFile(
      atPath: dirEntry.absolutePath,
      contents: nil,
      attributes: nil
    )
    let fileHandle = try FileHandle(forWritingTo: dirEntry.url)
    #endif
    let handle = try allocateIOSessionHandle(with: fileHandle, controller: controller)
    return (maxSize, handle)
  }

  override func close(handle: OcaIOSessionHandle, from controller: OcaController?) async throws {
    let fileHandle: IOSessionHandle = try resolveIOSessionHandle(handle, controller: controller)
    try fileHandle.close()
    try releaseIOSessionHandle(handle, controller: controller)
  }

  override func read(
    handle: OcaIOSessionHandle,
    position: OcaUint64,
    partSize: OcaUint64,
    controller: OcaController?
  ) async throws -> (OcaBoolean, OcaLongBlob) {
    let fileHandle: IOSessionHandle = try resolveIOSessionHandle(handle, controller: controller)
    do {
      guard position + partSize <= maxSize else {
        throw Ocp1Error.arrayOrDataTooBig
      }
      #if canImport(IORing)
      let size = try fileHandle.getSize()
      var data = [UInt8](repeating: 0, count: Int(partSize))

      try await IORing.shared.read(
        into: &data,
        count: Int(partSize),
        offset: IORing.Offset(position),
        from: fileHandle
      )
      let complete = position + partSize >= OcaUint64(size)
      #else
      try fileHandle.seek(toOffset: position)
      guard let data = try fileHandle.read(upToCount: Int(partSize)) else {
        throw Ocp1Error.datasetReadFailed
      }
      let complete = fileHandle.availableData.count == 0
      #endif
      return (complete, .init(data))
    } catch {
      throw Ocp1Error.datasetReadFailed
    }
  }

  override func write(
    handle: OcaIOSessionHandle,
    position: OcaUint64,
    part: OcaLongBlob,
    from controller: OcaController?
  ) async throws {
    let fileHandle: IOSessionHandle = try resolveIOSessionHandle(handle, controller: controller)
    guard position + OcaUint64(part.count) <= maxSize else {
      throw Ocp1Error.arrayOrDataTooBig
    }
    if let maxTotalSize {
      let url = try dirEntry.url
      let ownSize = OcaUint64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
      let newSize = max(ownSize, position + OcaUint64(part.count))
      guard try fileDatasetUsage(at: basePath, excluding: url) + newSize <= maxTotalSize else {
        throw Ocp1Error.arrayOrDataTooBig
      }
    }
    do {
      #if canImport(IORing)
      _ = try await IORing.shared.write(
        Array(part),
        count: Int(part.count),
        offset: IORing.Offset(position),
        to: fileHandle
      )
      #else
      try fileHandle.seek(toOffset: position)
      try fileHandle.write(contentsOf: part)
      try fileHandle.truncate(atOffset: position + UInt64(part.count))
      #endif
    } catch {
      throw Ocp1Error.datasetWriteFailed
    }
  }

  override func clear(handle: OcaIOSessionHandle, from controller: OcaController?) async throws {
    let fileHandle: IOSessionHandle = try resolveIOSessionHandle(handle, controller: controller)
    do {
      #if canImport(IORing)
      try fileHandle.resize(to: 0)
      #else
      try fileHandle.seek(toOffset: 0)
      try fileHandle.truncate(atOffset: 0)
      #endif
    } catch {
      throw Ocp1Error.datasetWriteFailed
    }
  }

  override func getDataSetSizes() async throws -> (OcaUint64, OcaUint64) {
    try (dirEntry.size, maxSize)
  }
}

#endif
