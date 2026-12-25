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

import AsyncExtensions
import DequeModule
@_spi(SwiftOCAPrivate)
import SwiftOCA
import Synchronization

extension OcaController {
  typealias ID = ObjectIdentifier

  nonisolated var id: ID {
    ObjectIdentifier(self)
  }
}

@OcaDevice
open class OcaRoot: CustomStringConvertible, Codable, Sendable, _OcaObjectKeyPathRepresentable {
  open nonisolated class var classID: OcaClassID { OcaClassID("1") }
  open nonisolated class var classVersion: OcaClassVersionNumber { 3 }

  public nonisolated let objectNumber: OcaONo
  public nonisolated let lockable: OcaBoolean
  public nonisolated let role: OcaString

  public internal(set) weak var deviceDelegate: OcaDevice?

  enum LockState: Equatable, Sendable, CustomStringConvertible {
    /// Oca-1-2023 uses this confusing `NoReadWrite` and `NoWrite` nomenclature
    case unlocked
    case lockedNoWrite(OcaController.ID)
    case lockedNoReadWrite(OcaController.ID)

    var lockState: OcaLockState {
      switch self {
      case .unlocked:
        .noLock
      case .lockedNoWrite:
        .lockNoWrite
      case .lockedNoReadWrite:
        .lockNoReadWrite
      }
    }

    var description: String {
      switch self {
      case .unlocked:
        "Unlocked"
      case .lockedNoWrite:
        "Read locked"
      case .lockedNoReadWrite:
        "Read/write locked"
      }
    }
  }

  var lockStateSubject = AsyncCurrentValueSubject<LockState>(.unlocked)

  private func notifySubscribers(
    lockState: LockState
  ) async throws {
    try await notifySubscribers(
      propertyID: OcaPropertyID("1.6"),
      value: lockState.lockState,
      changeType: .currentChanged
    )
  }

  /// Emits a PropertyChanged event for a property. Controllers replace the whole
  /// property value on item changes too, so `value` must be the complete collection.
  public func notifySubscribers<T: Codable & Sendable>(
    propertyID: OcaPropertyID,
    value: T,
    changeType: OcaPropertyChangeType
  ) async throws {
    if beginSendingChange() {
      await send(propertyID: propertyID, value: value, changeType: changeType)
      endSendingChange()
    } else {
      await enqueueChangeAndWait { [self] in
        await send(propertyID: propertyID, value: value, changeType: changeType)
      }
    }
  }

  final func enqueueChange<T: Codable & Sendable>(propertyID: OcaPropertyID, value: T) {
    enqueueChange { [self] in
      await send(propertyID: propertyID, value: value, changeType: .currentChanged)
    }
  }

  final func send<T: Codable & Sendable>(
    propertyID: OcaPropertyID,
    value: T,
    changeType: OcaPropertyChangeType
  ) async {
    let event = OcaEvent(emitterONo: objectNumber, eventID: OcaPropertyChangedEventID)
    let parameters = OcaPropertyChangedEventData<T>(
      propertyID: propertyID,
      propertyValue: value,
      changeType: changeType
    )

    try? await deviceDelegate?.notifySubscribers(
      event,
      parameters: parameters
    )
  }

  private struct PendingChange {
    let send: @OcaDevice () async -> ()
  }

  private var pendingChanges = Deque<PendingChange>()
  private var isSendingChange = false

  final func enqueueChange(_ send: @escaping @OcaDevice () async -> ()) {
    pendingChanges.append(PendingChange(send: send))
    if pendingChanges.count == 1, !isSendingChange { startSendingPendingChanges() }
  }

  final func enqueueChangeAndWait(_ send: @escaping @OcaDevice () async -> ()) async {
    pendingChanges.append(PendingChange(send: send))
    guard !isSendingChange else { return }
    isSendingChange = true
    await Task {
      for _ in 0..<pendingChanges.count { await pendingChanges.popFirst()?.send() }
      endSendingChange()
    }.value
  }

  final func beginSendingChange() -> Bool {
    guard !isSendingChange, pendingChanges.isEmpty else { return false }
    isSendingChange = true
    return true
  }

  final func endSendingChange() {
    isSendingChange = false
    if !pendingChanges.isEmpty { startSendingPendingChanges() }
  }

  final func discardPendingChanges() {
    pendingChanges = []
  }

  private func startSendingPendingChanges() {
    Task {
      guard !isSendingChange else { return }
      isSendingChange = true
      while let change = pendingChanges.popFirst() { await change.send() }
      isSendingChange = false
    }
  }

  /// Properties that reflect live device state and are never persisted in datasets.
  open class var transientPropertyIDs: Set<OcaPropertyID> { [] }

  var lockState: LockState {
    get {
      lockStateSubject.value
    }
    set {
      lockStateSubject.value = newValue
    }
  }

  private func setLockState(_ newValue: LockState) async {
    lockState = newValue
    try? await notifySubscribers(lockState: newValue)
  }

  public nonisolated class var classIdentification: OcaClassIdentification {
    OcaClassIdentification(classID: classID, classVersion: classVersion)
  }

  public var objectIdentification: OcaObjectIdentification {
    OcaObjectIdentification(oNo: objectNumber, classIdentification: Self.classIdentification)
  }

  public required init(
    objectNumber: OcaONo? = nil,
    lockable: OcaBoolean = true,
    role: OcaString? = nil,
    deviceDelegate: OcaDevice? = nil,
    addToRootBlock: Bool = true
  ) async throws {
    if let objectNumber {
      precondition(objectNumber != OcaInvalidONo)
      self.objectNumber = objectNumber
    } else {
      self.objectNumber = await deviceDelegate?.allocateObjectNumber() ?? OcaInvalidONo
    }
    self.lockable = lockable
    self.role = role ?? String(self.objectNumber)
    self.deviceDelegate = deviceDelegate
    // the class's key paths, for deinit, which cannot reach the isolated table itself
    _ = allDevicePropertyKeyPaths
    if let deviceDelegate {
      try await deviceDelegate.register(object: self, addToRootBlock: addToRootBlock)
    }
  }

  deinit {
    for (_, propertyKeyPath) in OcaDevicePropertyKeyPathCache.shared.cachedKeyPaths(for: self) {
      let property = self[keyPath: propertyKeyPath] as! (any OcaDevicePropertyRepresentable)
      property.finish()
    }
  }

  enum CodingKeys: String, CodingKey {
    case objectNumber = "oNo"
    case classIdentification = "1.1"
    case lockable = "1.2"
    case role = "1.3"
  }

  public nonisolated func encode(to encoder: Encoder) throws {
    // Always encode as just the object number. Deep serialization of object
    // state is handled by OcaBlock.serialize() which calls serialize() on
    // each action object directly, not through Codable.
    var container = encoder.singleValueContainer()
    try container.encode(objectNumber)
  }

  public required nonisolated init(from decoder: Decoder) throws {
    throw DecodingError.objectNotDecodable(decoder)
  }

  open nonisolated var description: String {
    let objectNumberString = "0x\(objectNumber.hexString(width: 8))"
    return "\(type(of: self))(objectNumber: \(objectNumberString), role: \(role))"
  }

  private func handlePropertyAccessor(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async throws -> Ocp1Response {
    guard let method = OcaDevicePropertyKeyPathCache.shared
      .lookupMethod(command.methodID, for: self)
    else {
      await deviceDelegate?.logger.info("unknown property accessor method \(command)")
      throw Ocp1Error.status(.notImplemented)
    }

    let property = self[keyPath: method.1] as! (any OcaDevicePropertyRepresentable)

    switch method.0 {
    case .getter:
      try decodeNullCommand(command)
      try await ensureReadable(by: controller, command: command)
      // name the response's parameters after the property, for a protocol that has names
      return try await property.getResponse(
        for: controller,
        names: controller.controlProtocol == .ocp1
          ? nil
          : property.responseNames(propertyName: method.2)
      )
    case .setter:
      try await ensureWritable(by: controller, command: command)
      try await property.set(object: self, command: command)
      return Ocp1Response()
    }
  }

  // Besides GetRole, OcaRoot's own methods make no lock check: a controller must be able to
  // tell an object's class, and whether it is locked, while another controller holds its lock.
  @OcaDeviceMethod(SwiftOCA.OcaRoot.Methods.getClassIdentification, access: .unchecked)
  func getClassIdentification(from controller: any OcaController) -> OcaClassIdentification {
    objectIdentification.classIdentification
  }

  @OcaDeviceMethod(SwiftOCA.OcaRoot.Methods.getLockable, access: .unchecked)
  func getLockable(from controller: any OcaController) -> OcaBoolean {
    lockable
  }

  @OcaDeviceMethod(SwiftOCA.OcaRoot.Methods.getRole, access: .read)
  func getRole(from controller: any OcaController) -> OcaString {
    role
  }

  @OcaDeviceMethod(SwiftOCA.OcaRoot.Methods.getLockState, access: .unchecked)
  func getLockState(from controller: any OcaController) -> OcaLockState {
    lockState.lockState
  }

  /// The methods this class answers from a table rather than a `handleCommand` arm,
  /// its parent's first. `@OcaDeviceClass` writes it from the class's
  /// `@OcaDeviceMethod` methods; here by hand, as there is no parent to extend.
  /// `handleCommand` consults it for a command no subclass arm took, and a bridge reads
  /// it to present the methods.
  open class var devicePropertyKeyPaths: [String: AnyKeyPath] { [:] }

  /// The AES70 name of each device property's type as this class declares it, by the
  /// property's name, its parent's first: `OcaDB` rather than the `Float` it stands for.
  open class var devicePropertyTypeNames: [String: String] { [:] }

  /// What the model deprecates of each device property, by the property's name, its
  /// parent's first. `@OcaDeviceClass` writes it from the `deprecated` arguments.
  open class var devicePropertyDeprecations: [String: OcaPropertyDeprecation] { [:] }

  /// The model's names for device property accessors not named after their property, by
  /// the property's name, its parent's first. `@OcaDeviceClass` writes it.
  open class var devicePropertyAccessorNames: [String: OcaPropertyAccessorNames] { [:] }

  /// The device properties declared `hidden`, which introspection leaves out with their
  /// accessors, its parent's first. `@OcaDeviceClass` writes it.
  open class var hiddenDeviceProperties: Set<String> { [] }

  /// The events the class emits, its parent's first. A class that emits one of its own
  /// overrides this, adding it to its parent's.
  open class var deviceEvents: [OcaDeviceEventDescriptor] {
    [OcaDeviceEventDescriptor(
      eventID: OcaPropertyChangedEventID,
      name: "PropertyChanged",
      eventDataType: OcaPropertyChangedEventData<OcaBoolean>.self
    )]
  }

  open class var deviceMethods: [OcaDeviceMethodDescriptor] {
    [
      _ocaDeviceMethod_getClassIdentification(Void.self),
      _ocaDeviceMethod_getLockable(Void.self),
      _ocaDeviceMethod_setLockNoReadWrite(Void.self),
      _ocaDeviceMethod_unlock(Void.self),
      _ocaDeviceMethod_getRole(Void.self),
      _ocaDeviceMethod_setLockNoWrite(Void.self),
      _ocaDeviceMethod_getLockState(Void.self),
    ]
  }

  /// A subclass's own arms run first; what they decline comes here, to the table and
  /// then to the property accessors.
  open func handleCommand(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async throws -> Ocp1Response {
    if let method = Self.deviceMethod(for: command.methodID) {
      return try await method.handle(self, command, controller)
    }
    return try await handlePropertyAccessor(command, from: controller)
  }

  public var isContainer: Bool {
    false
  }

  public func isReadLocked(by controller: any OcaController) -> Bool {
    switch lockState {
    case .unlocked:
      break
    case .lockedNoWrite:
      break
    case let .lockedNoReadWrite(lockholder):
      guard controller.id == lockholder else {
        return true
      }
    }

    return false
  }

  open func ensureReadable(
    by controller: any OcaController,
    command: Ocp1Command
  ) async throws {
    if let deviceManager = await deviceDelegate?.deviceManager, deviceManager != self {
      try await deviceManager.ensureReadable(by: controller, command: command)
    }

    guard !isReadLocked(by: controller) else {
      throw Ocp1Error.status(.locked)
    }
  }

  public func isWriteLocked(by controller: any OcaController) -> Bool {
    switch lockState {
    case .unlocked:
      break
    case let .lockedNoWrite(lockholder):
      fallthrough
    case let .lockedNoReadWrite(lockholder):
      guard controller.id == lockholder else {
        return true
      }
    }

    return false
  }

  /// Important note: when subclassing you will typically want to override ensureWritable() to
  /// implement your own form of access control.
  open func ensureWritable(
    by controller: any OcaController,
    command: Ocp1Command
  ) async throws {
    if let deviceManager = await deviceDelegate?.deviceManager, deviceManager != self {
      try await deviceManager.ensureWritable(by: controller, command: command)
    }

    guard !isWriteLocked(by: controller) else {
      throw Ocp1Error.status(.locked)
    }
  }

  @OcaDeviceMethod(SwiftOCA.OcaRoot.Methods.setLockNoWrite, access: .unchecked)
  func setLockNoWrite(from controller: any OcaController) async throws {
    guard controller.flags.contains(.supportsLocking) else {
      throw Ocp1Error.status(.permissionDenied)
    }

    if !lockable {
      throw Ocp1Error.status(.notImplemented)
    }

    switch lockState {
    case .unlocked:
      await setLockState(.lockedNoWrite(controller.id))
    case .lockedNoWrite:
      throw Ocp1Error.status(.locked)
    case let .lockedNoReadWrite(lockholder):
      guard controller.id == lockholder else {
        throw Ocp1Error.status(.locked)
      }
      // downgrade lock
      await setLockState(.lockedNoWrite(controller.id))
    }
  }

  @OcaDeviceMethod(SwiftOCA.OcaRoot.Methods.setLockNoReadWrite, access: .unchecked)
  func setLockNoReadWrite(from controller: any OcaController) async throws {
    guard controller.flags.contains(.supportsLocking) else {
      throw Ocp1Error.status(.permissionDenied)
    }

    if !lockable {
      throw Ocp1Error.status(.notImplemented)
    }

    switch lockState {
    case .unlocked:
      await setLockState(.lockedNoReadWrite(controller.id))
    case let .lockedNoWrite(lockholder):
      guard controller.id == lockholder else {
        throw Ocp1Error.status(.locked)
      }
      await setLockState(.lockedNoReadWrite(controller.id))
    case .lockedNoReadWrite:
      throw Ocp1Error.status(.locked)
    }
  }

  @OcaDeviceMethod(SwiftOCA.OcaRoot.Methods.unlock, access: .unchecked)
  func unlock(from controller: any OcaController) async throws {
    guard controller.flags.contains(.supportsLocking) else {
      throw Ocp1Error.status(.permissionDenied)
    }

    if !lockable {
      throw Ocp1Error.status(.notImplemented)
    }

    switch lockState {
    case .unlocked:
      throw Ocp1Error.status(.invalidRequest)
    case let .lockedNoWrite(lockholder):
      fallthrough
    case let .lockedNoReadWrite(lockholder):
      guard controller.id == lockholder else {
        throw Ocp1Error.status(.locked)
      }
      await setLockState(.unlocked)
    }
  }

  func setLockState(to lockState: OcaLockState, controller: any OcaController) async -> Bool {
    do {
      switch lockState {
      case .noLock:
        try await unlock(from: controller)
      case .lockNoWrite:
        try await setLockNoWrite(from: controller)
      case .lockNoReadWrite:
        try await setLockNoReadWrite(from: controller)
      }
      return true
    } catch {
      return false
    }
  }

  #if NonEmbeddedBuild
  open func serialize(
    flags: SerializationFlags = [],
    filter: SerializationFilterFunction? = nil
  ) throws -> [String: any Sendable] {
    var dict = [String: any Sendable]()

    precondition(objectNumber != OcaInvalidONo)

    guard self is OcaWorker || self is OcaManager || self is OcaAgent || self is OcaNetworkApplication else {
      return [:]
    }

    dict[objectNumberJSONKey] = objectNumber.rawValue
    dict[classIDJSONKey] = Self.classID.description
    for (_, propertyKeyPath) in allDevicePropertyKeyPaths {
      let property = self[keyPath: propertyKeyPath] as! (any OcaDevicePropertyRepresentable)
      if Self.transientPropertyIDs.contains(property.propertyID) { continue }
      if let filter {
        switch filter(self, property.propertyID, property.wrappedValue) {
        case .ok:
          break
        case .ignore:
          continue
        case let .replace(newValue):
          // a caller-supplied replacement bypasses getJsonValue's sanitization
          dict[property.propertyID.description] = _jsonNonFiniteSafe(newValue)
          continue
        }
      }
      do {
        dict[property.propertyID.description] = try property.getJsonValue()
      } catch {
        guard flags.contains(.ignoreEncodingErrors) else {
          throw error
        }
      }
    }

    return dict
  }

  private static let _globalTypePropertyID = OcaPropertyID("3.5")

  open func deserialize(
    jsonObject: [String: Sendable],
    flags: DeserializationFlags = [],
    filter: DeserializationFilterFunction? = nil
  ) async throws {
    guard let deviceDelegate else { throw Ocp1Error.notConnected }
    let logger = await deviceDelegate.logger

    guard let classIDString = jsonObject[classIDJSONKey] as? String else {
      logger.warning("bad or missing object class when deserializing")
      throw Ocp1Error.objectClassMismatch
    }

    let classID = try OcaClassID(unsafeString: classIDString)

    // OcaRoot's ID, "1", which every class descends from, names no object's class
    guard classID.fields.count > 1,
          objectIdentification.classIdentification.classID.isSubclass(of: classID)
    else {
      logger.warning("object class mismatch between \(self) and \(classID)")
      throw Ocp1Error.objectClassMismatch
    }

    if let blockGlobalType = (self as? any OcaBlockContainer)?.globalType,
       let jsonGlobalType = jsonObject[Self._globalTypePropertyID.description] as? [String: Any]
    {
      guard let jsonGlobalType = OcaGlobalTypeIdentifier(jsonObject: jsonGlobalType) else {
        logger.warning("bad or missing global type ID when deserializing")
        throw Ocp1Error.status(.badFormat)
      }

      guard jsonGlobalType == blockGlobalType else {
        logger
          .warning(
            "global type ID mismatch between: decoded \(jsonGlobalType), but expected \(blockGlobalType)"
          )
        throw Ocp1Error.globalTypeMismatch
      }
    } else {
      guard let oNo = (jsonObject[objectNumberJSONKey] as? OcaUint32).map(OcaONo.init(rawValue:)) else {
        logger.warning("bad or missing object number when deserializing")
        throw Ocp1Error.status(.badFormat)
      }

      guard objectNumber == oNo else {
        logger.warning("object number mismatch between \(self) and \(oNo)")
        throw Ocp1Error.status(.badONo)
      }
    }

    for (_, propertyKeyPath) in allDevicePropertyKeyPaths {
      let property = self[keyPath: propertyKeyPath] as! (any OcaDevicePropertyRepresentable)
      let propertyName = property.propertyID.description

      if Self.transientPropertyIDs.contains(property.propertyID) { continue }
      guard let value = jsonObject[propertyName] else {
        if flags.contains(.ignoreMissingProperties) {
          continue
        } else {
          logger.warning("JSON object \(jsonObject) is missing \(propertyName)")
          throw Ocp1Error.status(.parameterOutOfRange)
        }
      }

      var effectiveValue = value
      if let filter {
        switch await filter(self, property.propertyID, value) {
        case .ok:
          break
        case .ignore:
          continue
        case let .replace(newValue):
          effectiveValue = newValue
        }
      }

      do {
        try await property.set(object: self, jsonValue: effectiveValue, device: deviceDelegate)
      } catch {
        logger
          .warning(
            "failed to set value \(value) on property \(propertyName) of \(self): \(error)"
          )
        if !flags.contains(.ignoreDecodingErrors) { throw error }
      }
    }
  }

  public var jsonObject: [String: any Sendable] {
    try! serialize(flags: .ignoreEncodingErrors)
  }
  #endif
}

extension OcaRoot: Equatable {
  public nonisolated static func == (lhs: OcaRoot, rhs: OcaRoot) -> Bool {
    lhs.objectNumber == rhs.objectNumber
  }
}

extension OcaRoot: Hashable {
  public nonisolated func hash(into hasher: inout Hasher) {
    hasher.combine(objectNumber)
  }
}

protocol _OcaObjectKeyPathRepresentable: OcaRoot {}

extension OcaRoot {
  fileprivate nonisolated var _metaTypeObjectIdentifier: ObjectIdentifier {
    ObjectIdentifier(type(of: self))
  }

  var allDevicePropertyKeyPaths: [String: AnyKeyPath] {
    OcaDevicePropertyKeyPathCache.shared.keyPaths(for: self)
  }

  /// Signals every change to any device property of this object, each element being the
  /// ID of the property whose value changed (each property's current value is signalled
  /// first). Lets another object follow this one without this one knowing about it.
  /// Ends when the object is deinitialised.
  public var propertyChanges: AnyAsyncSequence<OcaPropertyID> {
    let changes = allDevicePropertyKeyPaths.values.compactMap { keyPath in
      (self[keyPath: keyPath] as? any OcaDevicePropertyRepresentable)?.changeSignals
    }
    return AsyncMergeSequence(changes).eraseToAnyAsyncSequence()
  }
}

private final class OcaDevicePropertyKeyPathCache: Sendable {
  fileprivate static let shared = OcaDevicePropertyKeyPathCache()

  enum AccessorType: Sendable {
    case getter
    case setter
  }

  private struct CacheEntry: Sendable {
    let keyPaths: [String: AnyKeyPath]
    /// accessor kind, key path, and the property's Swift name
    let methods: [OcaMethodID: (AccessorType, AnyKeyPath, String)]

    private init(keyPaths: [String: AnyKeyPath], object: some OcaRoot) {
      self.keyPaths = keyPaths
      methods = keyPaths.reduce(into: [:]) {
        guard let value = object[keyPath: $1.value] as? any OcaDevicePropertyRepresentable else {
          return
        }
        if let getMethodID = value.getMethodID {
          $0[getMethodID] = (.getter, $1.value, $1.key)
        }
        if let setMethodID = value.setMethodID {
          $0[setMethodID] = (.setter, $1.value, $1.key)
        }
      }
    }

    @OcaDevice
    fileprivate init(object: some OcaRoot) {
      let keyPaths = type(of: object).devicePropertyKeyPaths
      self.init(keyPaths: keyPaths, object: object)
    }
  }

  private let _cache = Mutex([ObjectIdentifier: CacheEntry]())

  @OcaDevice
  private func cacheEntry(for object: some OcaRoot) -> CacheEntry {
    let key = object._metaTypeObjectIdentifier
    if let cacheEntry = _cache.withLock({ $0[key] }) {
      return cacheEntry
    }

    let cacheEntry = CacheEntry(object: object)
    return _cache.withLock { cache in
      if let existing = cache[key] {
        return existing
      }
      cache[key] = cacheEntry
      return cacheEntry
    }
  }

  @OcaDevice
  fileprivate func keyPaths(for object: some OcaRoot) -> [String: AnyKeyPath] {
    cacheEntry(for: object).keyPaths
  }

  fileprivate func cachedKeyPaths(for object: some OcaRoot) -> [String: AnyKeyPath] {
    _cache.withLock { $0[object._metaTypeObjectIdentifier] }?.keyPaths ?? [:]
  }

  @OcaDevice
  fileprivate func lookupMethod(
    _ methodID: OcaMethodID,
    for object: some OcaRoot
  ) -> (AccessorType, AnyKeyPath, String)? {
    cacheEntry(for: object).methods[methodID]
  }
}

/// An object the device tells of its own registration: once registered, with the device's
/// other objects to be found, and once deregistered. Neither throws: the object is
/// registered, or gone, by then. A subclass overriding either must call `super`, or the class's
/// own handling, a counter set owner's for one, is lost.
@OcaDevice
public protocol OcaRegistrationObserving: OcaRoot {
  func didRegister() async
  func didDeregister() async
}

@OcaDevice
public protocol OcaOwnable: OcaRoot {
  var owner: OcaONo { get set }
  /// The ID of the property that holds the owner, which differs between classes.
  @_spi(SwiftOCAPrivate)
  nonisolated static var ownerPropertyID: OcaPropertyID { get }
}

public extension OcaOwnable {
  func getOwnerObject<T>() async -> OcaBlock<T>? {
    await deviceDelegate?.objects[owner] as? OcaBlock<T>
  }
}

@OcaDevice
protocol OcaLabelRepresentable: OcaRoot {
  var label: OcaString { get set }
  /// The ID of the property that holds the label, which differs between classes.
  nonisolated static var labelPropertyID: OcaPropertyID { get }
}

/// protocol for forwarding an event
@_spi(SwiftOCAPrivate)
public protocol _OcaEventForwarding {
  func forward(event: OcaEvent, eventData: OcaAnyPropertyChangedEventData) async throws
}

/// forward an event to a local object
@_spi(SwiftOCAPrivate)
extension OcaRoot: _OcaEventForwarding {
  @_spi(SwiftOCAPrivate) @OcaDevice
  public func forward(event: OcaEvent, eventData: OcaAnyPropertyChangedEventData) async throws {
    guard event.emitterONo == objectNumber, event.eventID == OcaPropertyChangedEventID else {
      throw Ocp1Error.unhandledEvent
    }

    for (_, propertyKeyPath) in allDevicePropertyKeyPaths {
      let property = self[keyPath: propertyKeyPath] as! (any OcaDevicePropertyRepresentable)
      guard property.propertyID == eventData.propertyID else { continue }
      try await property.set(object: self, eventData: eventData)
    }
  }
}

/// forward an event to a remote object (implementation is in SwiftOCA as it uses private API)
@_spi(SwiftOCAPrivate)
extension SwiftOCA.OcaRoot: _OcaEventForwarding {}

/// copy all device property values from a local object to a remote object
@_spi(SwiftOCAPrivate)
public extension OcaRoot {
  @_spi(SwiftOCAPrivate)
  func copyProperties(to remoteObject: SwiftOCA.OcaRoot) async throws {
    for (_, propertyKeyPath) in allDevicePropertyKeyPaths {
      let property = self[keyPath: propertyKeyPath] as! (any OcaDevicePropertyRepresentable)
      try await property._forward(to: remoteObject)
    }
  }
}

public extension DecodingError {
  /// What a device object's `init(from:)` throws. Device objects are `Codable` because
  /// the property and event types that hold them require it, but they are never
  /// decoded: only the device can resolve an object number to an object, and a
  /// `Decoder` cannot reach it.
  static func objectNotDecodable(_ decoder: Decoder) -> DecodingError {
    .dataCorrupted(.init(
      codingPath: decoder.codingPath,
      debugDescription: "device objects are resolved by object number, not decoded"
    ))
  }
}
