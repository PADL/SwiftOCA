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

#if NonEmbeddedBuild && canImport(SQLite)

import Foundation
import SQLite
import SwiftOCA

public actor OcaSQLiteDatasetStorageProvider: OcaDatasetStorageProvider {
  private let _db: SendableConnectionBox
  let validDatasetONos: ClosedRange<OcaONo>
  let validBlockONos: Set<OcaONo>
  /// largest dataset, in bytes, that controllers may store; nil for no limit
  let maxDatasetSize: OcaUint64?
  /// largest the database may grow to, in bytes; nil for no limit
  let maxTotalSize: OcaUint64?
  weak var deviceDelegate: OcaDevice?

  private var db: Connection { _db.connection }

  private let datasets = Table(OcaSQLiteDatasetSchema.tableName)
  private let colDatasetONo = SQLite.Expression<Int64>(OcaSQLiteDatasetSchema.colDatasetONo)
  private let colTargetONo = SQLite.Expression<Int64?>(OcaSQLiteDatasetSchema.colTargetONo)
  private let colName = SQLite.Expression<String>(OcaSQLiteDatasetSchema.colName)
  private let colMimeType = SQLite.Expression<String>(OcaSQLiteDatasetSchema.colMimeType)
  private let colData = SQLite.Expression<String?>(OcaSQLiteDatasetSchema.colData)

  public init(
    path: String,
    validDatasetONos: ClosedRange<OcaONo> = 0x10000...0x1FFFF,
    validBlockONos: Set<OcaONo> = [OcaRootBlockONo],
    maxDatasetSize: OcaUint64? = nil,
    maxTotalSize: OcaUint64? = nil,
    deviceDelegate: OcaDevice?
  ) throws {
    let db = try Connection(path)
    // Tuned for frequent writes to flash storage with limited write cycles.
    // auto_vacuum must be set before any table is created; it only takes effect
    // on newly created databases (existing databases keep the mode they were
    // created with), so NONE avoids pointer-map maintenance on every write for
    // new databases without requiring a migration VACUUM of deployed ones.
    try db.run("PRAGMA auto_vacuum = NONE")
    // WAL batches main-database writes into checkpoints, roughly halving write
    // amplification versus the rollback journal, while synchronous = FULL keeps
    // every committed write durable across a power cut (the WAL is fsynced on
    // each commit and replayed on recovery).
    try db.run("PRAGMA journal_mode = WAL")
    try db.run("PRAGMA synchronous = FULL")
    // Wait rather than fail immediately if an external tool (e.g. the sqlite3
    // CLI) briefly holds a lock.
    try db.run("PRAGMA busy_timeout = 5000")
    if let maxTotalSize {
      // max_page_count applies to this connection only, so it is set on every open. SQLite
      // won't set it below the database's current page count, so an existing database larger
      // than the cap keeps its size but cannot grow.
      let pageSize = try db.scalar("PRAGMA page_size") as! Int64
      _ = try db.scalar("PRAGMA max_page_count = \(max(1, Int64(clamping: maxTotalSize) / pageSize))")
    }
    _db = SendableConnectionBox(db)
    self.validDatasetONos = validDatasetONos
    self.validBlockONos = validBlockONos
    self.maxDatasetSize = maxDatasetSize
    self.maxTotalSize = maxTotalSize
    self.deviceDelegate = deviceDelegate

    let datasets = Table(OcaSQLiteDatasetSchema.tableName)
    let colDatasetONo = SQLite.Expression<Int64>(OcaSQLiteDatasetSchema.colDatasetONo)
    let colTargetONo = SQLite.Expression<Int64?>(OcaSQLiteDatasetSchema.colTargetONo)
    let colName = SQLite.Expression<String>(OcaSQLiteDatasetSchema.colName)
    let colMimeType = SQLite.Expression<String>(OcaSQLiteDatasetSchema.colMimeType)
    let colData = SQLite.Expression<String?>(OcaSQLiteDatasetSchema.colData)

    try db.run(datasets.create(ifNotExists: true) { t in
      t.column(colDatasetONo, primaryKey: true)
      t.column(colTargetONo)
      t.column(colName)
      t.column(colMimeType)
      t.column(colData)
    })
    try db.run(datasets.createIndex(colTargetONo, ifNotExists: true))
    try db.run(datasets.createIndex(colName, ifNotExists: true))
  }

  private func allocateONo() throws -> OcaONo {
    let existingONos = try Set(
      db.prepareRowIterator(datasets.select(colDatasetONo)).map { OcaONo($0[colDatasetONo]) }
    )

    for oNo in validDatasetONos {
      if !existingONos.contains(oNo) {
        return oNo
      }
    }

    throw Ocp1Error.invalidDatasetONo
  }

  private struct DatasetRowInfo: Sendable {
    let datasetONo: OcaONo
    let targetONo: OcaONo
    let name: OcaString
    let mimeType: OcaMimeType
  }

  /// the columns extractRowInfo reads, so enumerating datasets doesn't load their contents
  private var rowInfoColumns: [any Expressible] {
    [colDatasetONo, colTargetONo, colName, colMimeType]
  }

  private func extractRowInfo(_ row: Row) -> DatasetRowInfo {
    DatasetRowInfo(
      datasetONo: OcaONo(row[colDatasetONo]),
      targetONo: row[colTargetONo].map { OcaONo($0) } ?? OcaInvalidONo,
      name: row[colName],
      mimeType: row[colMimeType]
    )
  }

  private func makeDataset(from info: DatasetRowInfo) async throws -> OcaSQLiteDataset {
    if let existingDataset = await deviceDelegate?.resolve(objectIdentification: .init(
      oNo: info.datasetONo,
      classIdentification: OcaSQLiteDataset.classIdentification
    )) as? OcaSQLiteDataset {
      return existingDataset
    }

    return try await OcaSQLiteDataset(
      db: _db,
      datasetONo: info.datasetONo,
      targetONo: info.targetONo,
      name: info.name,
      mimeType: info.mimeType,
      maxSize: maxDatasetSize ?? .max,
      deviceDelegate: deviceDelegate
    )
  }

  public func getDatasetObjects(targetONo: OcaONo?) async throws -> [OcaDataset] {
    let query: Table = if let targetONo {
      datasets.select(rowInfoColumns)
        .filter(colTargetONo == Int64(targetONo) || colTargetONo == nil)
    } else {
      datasets.select(rowInfoColumns)
    }

    let rows = try db.prepareRowIterator(query).map(extractRowInfo)
    var results = [OcaDataset]()
    for info in rows {
      try await results.append(makeDataset(from: info))
    }
    return results
  }

  public func resolve(
    targetONo: OcaONo?,
    datasetONo: OcaONo
  ) async throws -> OcaDataset {
    var query = datasets.select(rowInfoColumns).filter(colDatasetONo == Int64(datasetONo))
    if let targetONo {
      precondition(targetONo != OcaInvalidONo)
      query = query.filter(colTargetONo == Int64(targetONo) || colTargetONo == nil)
    }

    guard let row = try db.pluck(query) else {
      throw Ocp1Error.unknownDataset
    }

    return try await makeDataset(from: extractRowInfo(row))
  }

  public func find(
    targetONo: OcaONo?,
    name: OcaString,
    nameComparisonType: OcaStringComparisonType
  ) async throws -> [OcaDataset] {
    var query = datasets.select(rowInfoColumns)

    if let targetONo {
      query = query.filter(colTargetONo == Int64(targetONo) || colTargetONo == nil)
    }

    let rows = try db.prepareRowIterator(query).compactMap {
      nameComparisonType.compare($0[colName], name) ? extractRowInfo($0) : nil
    }

    var results = [OcaDataset]()
    for info in rows {
      try await results.append(makeDataset(from: info))
    }
    return results
  }

  @discardableResult
  public func construct(
    classID: OcaClassID,
    targetONo: OcaONo,
    datasetONo: OcaONo?,
    name: OcaString,
    type: OcaMimeType,
    maxSize: OcaUint64,
    initialContents: OcaLongBlob,
    controller: OcaController?
  ) async throws -> OcaONo {
    guard classID.isSubclass(of: OcaDataset.classID) else {
      throw Ocp1Error.unknownDataset
    }
    guard OcaUint64(initialContents.count) <= maxDatasetSize ?? .max else {
      throw Ocp1Error.arrayOrDataTooBig
    }

    let oNo = try datasetONo ?? allocateONo()
    let json = String(data: Data(initialContents), encoding: .utf8)

    try withDatasetSizeCap {
      try db.run(datasets.insert(
        colDatasetONo <- Int64(oNo),
        colTargetONo <- Int64(targetONo),
        colName <- name,
        colMimeType <- type,
        colData <- json
      ))
    }

    _ = try await OcaSQLiteDataset(
      db: _db,
      datasetONo: oNo,
      targetONo: targetONo,
      name: name,
      mimeType: type,
      maxSize: maxDatasetSize ?? .max,
      deviceDelegate: deviceDelegate
    )
    await notifyDatasetObjectsChanged(for: targetONo, .itemAdded, device: deviceDelegate)

    return oNo
  }

  @discardableResult
  public func duplicate(
    oldDatasetONo: OcaONo,
    oldTargetONo: OcaONo?,
    newDatasetONo: OcaONo?,
    newTargetONo: OcaONo,
    newName: OcaString,
    newMaxSize: OcaUint64,
    controller: OcaController?
  ) async throws -> OcaONo {
    var query = datasets.filter(colDatasetONo == Int64(oldDatasetONo))
    if let oldTargetONo {
      query = query.filter(colTargetONo == Int64(oldTargetONo) || colTargetONo == nil)
    }

    guard let oldRow = try db.pluck(query) else {
      throw Ocp1Error.unknownDataset
    }

    let newONo = try newDatasetONo ?? allocateONo()

    var newData = oldRow[colData]
    let oldRowTargetONo = oldRow[colTargetONo].map { OcaONo($0) }
    if let existingData = newData, oldRowTargetONo != newTargetONo {
      guard let data = existingData.data(using: .utf8),
            var jsonObject = try JSONSerialization
            .jsonObject(with: data) as? [String: Any]
      else {
        throw Ocp1Error.invalidDatasetFormat
      }
      if jsonObject[objectNumberJSONKey] != nil {
        jsonObject[objectNumberJSONKey] = newTargetONo.rawValue
        let updatedData = try JSONSerialization.data(withJSONObject: jsonObject)
        newData = String(data: updatedData, encoding: .utf8)
      }
    }

    try withDatasetSizeCap {
      try db.run(datasets.insert(
        colDatasetONo <- Int64(newONo),
        colTargetONo <- Int64(newTargetONo),
        colName <- newName,
        colMimeType <- oldRow[colMimeType],
        colData <- newData
      ))
    }
    await notifyDatasetObjectsChanged(for: newTargetONo, .itemAdded, device: deviceDelegate)

    return newONo
  }

  public func delete(targetONo: OcaONo?, datasetONo: OcaONo) async throws {
    var query = datasets.filter(colDatasetONo == Int64(datasetONo))
    if let targetONo {
      query = query.filter(colTargetONo == Int64(targetONo) || colTargetONo == nil)
    }

    guard let row = try db.pluck(query.select(colTargetONo)), try db.run(query.delete()) > 0 else {
      throw Ocp1Error.unknownDataset
    }

    // Deliberately not reclaiming freed pages here: incremental_vacuum on every
    // delete moves pages and truncates the file, costing extra flash writes. The
    // dataset ONo space is small and bounded, so freed pages are simply reused.
    try? await deviceDelegate?.deregister(objectNumber: datasetONo)
    if let rowTargetONo = row[colTargetONo] {
      await notifyDatasetObjectsChanged(
        for: OcaONo(rowTargetONo),
        .itemDeleted,
        device: deviceDelegate
      )
    }
  }
}

#endif
