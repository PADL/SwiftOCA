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
#if NonEmbeddedBuild || !canImport(FoundationEssentials)
import Foundation
#else
import FoundationEssentials
#endif
@_spi(SwiftOCAPrivate)
import SwiftOCA

protocol OcaDevicePropertyRepresentable: Sendable {
  associatedtype Value: Codable & Sendable

  var propertyID: OcaPropertyID { get }
  var getMethodID: OcaMethodID? { get }
  var setMethodID: OcaMethodID? { get }
  var wrappedValue: Value { get }

  var subject: AsyncCurrentValueSubject<Value> { get }

  func getResponse(for controller: any OcaController, names: [String]?) async throws
    -> Ocp1Response

  /// The AES70-2A name of the accessor parameter where it differs from the Swift
  /// property name upper-cased; `nil` derives it.
  var ocp2GetName: String? { get }

  /// The AES70-2A name of the setter's parameter, where the model names it differently
  /// from the getter's response; `nil` uses `ocp2GetName`.
  var ocp2SetName: String? { get }

  /// OCP.2 names for the getter's response parameters, given the property's Swift name
  func responseNames(propertyName: String) -> [String]

  /// The type a controller reads and writes, which a wrapper that keeps more than the
  /// value (a bounded property's range) reports without the rest.
  var valueType: any (Codable & Sendable).Type { get }

  /// For a vector property, which is two OCA properties read and written together: the
  /// ID of its y component and the type of each component. Nil for any other property.
  var vectorComponents: (yPropertyID: OcaPropertyID, type: any (Codable & Sendable).Type)? { get }

  /// setters take an object so that subscribers can be notified

  func set(object: OcaRoot, command: Ocp1Command) async throws
  func set(object: OcaRoot, eventData: OcaPropertyChangedEventData<Value>) async throws
  func set(object: OcaRoot, eventData: OcaAnyPropertyChangedEventData) async throws

  #if NonEmbeddedBuild
  func getJsonValue() throws -> any Sendable
  func set(object: OcaRoot, jsonValue: Any, device: OcaDevice) async throws
  #endif
}

extension OcaDevicePropertyRepresentable {
  func finish() {
    subject.send(.finished)
  }

  var ocp2GetName: String? { nil }
  var ocp2SetName: String? { nil }

  /// The property's OCP.2 getter name given its Swift name.
  func getName(propertyName: String) -> String {
    ocp2GetName ?? Ocp2Naming.wireName(propertyName)
  }

  /// The name the setter's parameter carries, which the model sometimes spells
  /// differently from the getter's response.
  func setName(propertyName: String) -> String {
    ocp2SetName ?? getName(propertyName: propertyName)
  }

  func responseNames(propertyName: String) -> [String] {
    [getName(propertyName: propertyName)]
  }

  var valueType: any (Codable & Sendable).Type { Value.self }

  var vectorComponents: (yPropertyID: OcaPropertyID, type: any (Codable & Sendable).Type)? { nil }

  var async: AnyAsyncSequence<Value> {
    subject.eraseToAnyAsyncSequence()
  }

  /// Signals each change of the property's value, identified by the property's ID
  /// (the current value is signalled first).
  var changeSignals: AnyAsyncSequence<OcaPropertyID> {
    let propertyID = propertyID
    return subject.map { _ in propertyID }.eraseToAnyAsyncSequence()
  }
}

extension AsyncCurrentValueSubject: AsyncCurrentValueSubjectNilRepresentable
  where Element: ExpressibleByNilLiteral
{
  func sendNil() {
    send(nil)
  }
}

private protocol AsyncCurrentValueSubjectNilRepresentable {
  func sendNil()
}

@propertyWrapper
public struct OcaDeviceProperty<Value: Codable & Equatable & Sendable>:
  OcaDevicePropertyRepresentable, Sendable
{
  let subject: AsyncCurrentValueSubject<Value>

  /// The OCA property ID
  public let propertyID: OcaPropertyID

  /// The OCA get method ID
  public let getMethodID: OcaMethodID?

  /// The OCA set method ID, if present
  public let setMethodID: OcaMethodID?

  /// The AES70-2A name of the accessor parameter, where it differs from the Swift
  /// property name upper-cased (the model's `Name` for `deviceName`).
  public let ocp2GetName: String?

  /// The AES70-2A name of the setter's parameter, where the model names it differently
  /// from the getter's response; `nil` uses `ocp2GetName`.
  public let ocp2SetName: String?

  /// Placeholder only
  public var wrappedValue: Value {
    get { subject.value }
    nonmutating set { fatalError() }
  }

  public var projectedValue: AnyAsyncSequence<Value> {
    async
  }

  /// `getMethodName`/`setMethodName` name accessors the model does not name after the
  /// property, `deprecated` says which of them the model deprecates, and `hidden` leaves the
  /// property out of introspection; `@OcaDeviceClass` records these, the wrapper keeps none.
  public init(
    wrappedValue: Value,
    propertyID: OcaPropertyID,
    getMethodID: OcaMethodID? = nil,
    setMethodID: OcaMethodID? = nil,
    ocp2GetName: String? = nil,
    ocp2SetName: String? = nil,
    getMethodName: String? = nil,
    setMethodName: String? = nil,
    deprecated: OcaPropertyDeprecation = [],
    hidden: Bool = false
  ) {
    subject = AsyncCurrentValueSubject(wrappedValue)
    self.propertyID = propertyID
    self.getMethodID = getMethodID
    self.setMethodID = setMethodID
    self.ocp2GetName = ocp2GetName
    self.ocp2SetName = ocp2SetName
  }

  public init(
    propertyID: OcaPropertyID,
    getMethodID: OcaMethodID? = nil,
    setMethodID: OcaMethodID? = nil,
    ocp2GetName: String? = nil,
    ocp2SetName: String? = nil,
    getMethodName: String? = nil,
    setMethodName: String? = nil,
    deprecated: OcaPropertyDeprecation = [],
    hidden: Bool = false
  ) where Value: ExpressibleByNilLiteral {
    subject = AsyncCurrentValueSubject(nil)
    self.propertyID = propertyID
    self.getMethodID = getMethodID
    self.setMethodID = setMethodID
    self.ocp2GetName = ocp2GetName
    self.ocp2SetName = ocp2SetName
  }

  func get() -> Value {
    subject.value
  }

  private func setAndNotifySubscribers(object: OcaRoot, _ newValue: Value) async {
    guard newValue != subject.value else { return }
    subject.send(newValue)
    try? await notifySubscribers(object: object, newValue)
  }

  private func isNil(_ value: Value) -> Bool {
    _isNone(value)
  }

  func getResponse(for controller: any OcaController, names: [String]?) async throws
    -> Ocp1Response
  {
    let value: Value = get()
    // OCP.1 has no encoding for no value; OCP.2 has null. To a controller, a property the
    // device has no value for is one it does not implement.
    if isNil(value), controller.controlProtocol == .ocp1 {
      throw Ocp1Error.status(.notImplemented)
    }
    return try controller.encodeResponse(value, names: names)
  }

  #if NonEmbeddedBuild
  func getJsonValue() throws -> any Sendable {
    let jsonValue: any Sendable = if isNil(subject.value) {
      #if canImport(Foundation) && !canImport(FoundationEssentials)
      NSNull()
      #else
      (any Sendable)?.none
      #endif
    } else if JSONSerialization.isValidJSONObject(subject.value) {
      subject.value
    } else {
      try reencodeAsValidJSONObject(subject.value)
    }

    return jsonValue
  }
  #endif

  func set(object: OcaRoot, command: Ocp1Command) async throws {
    let newValue: Value = try OcaRoot.decodeCommand(command)
    await setAndNotifySubscribers(object: object, newValue)
  }

  func set(object: OcaRoot, eventData: OcaPropertyChangedEventData<Value>) async throws {
    switch eventData.changeType {
    case .currentChanged:
      await setAndNotifySubscribers(object: object, eventData.propertyValue)
    default:
      throw Ocp1Error.unhandledEvent
    }
  }

  func set(
    object: OcaRoot,
    eventData typeErasedEventData: OcaAnyPropertyChangedEventData
  ) async throws {
    try await set(
      object: object,
      eventData: OcaPropertyChangedEventData<Value>(eventData: typeErasedEventData)
    )
  }

  #if NonEmbeddedBuild
  func set(object: OcaRoot, jsonValue: Any, device: OcaDevice) async throws {
    if jsonValue is NSNull {
      if let subject = subject as? AsyncCurrentValueSubjectNilRepresentable {
        if !isNil(self.subject.value) { subject.sendNil() }
      } else {
        throw Ocp1Error.status(.badFormat)
      }
    } else if let values = jsonValue as? [[String: Sendable]] {
      var objects = [OcaRoot]()
      for value in values {
        if let object = try? await device.deserialize(jsonObject: value, flags: .ignoreAllErrors) {
          objects.append(object)
        }
      }
      guard let objects = objects as? Value else {
        throw Ocp1Error.status(.badFormat)
      }
      await setAndNotifySubscribers(object: object, objects)
    } else if subject.value is [OcaRoot], let objectNumbers = (jsonValue as? [OcaUint32])?.map(OcaONo.init(rawValue:)) {
      // resolve an array of object numbers to objects (only when property holds OcaRoot references)
      var objects = [OcaRoot]()
      for oNo in objectNumbers {
        if let resolved = await device.objects[oNo] {
          objects.append(resolved)
        }
      }
      guard let objects = objects as? Value else {
        throw Ocp1Error.status(.badFormat)
      }
      await setAndNotifySubscribers(object: object, objects)
    } else if subject.value is OcaRoot, let objectNumber = (jsonValue as? OcaUint32).map(OcaONo.init(rawValue:)) {
      // resolve a single object number to an object (only when property holds an OcaRoot reference)
      guard let resolved = await device.objects[objectNumber] as? Value else {
        throw Ocp1Error.status(.badFormat)
      }
      await setAndNotifySubscribers(object: object, resolved)
    } else {
      if JSONSerialization.isValidJSONObject(subject.value),
         let newValue = jsonValue as? Value
      {
        // Value is a JSON-native type (e.g. dictionary, array) — direct cast
        await setAndNotifySubscribers(object: object, newValue)
      } else if let string = jsonValue as? String {
        // Darwin's JSONSerialization yields fragments as NSString, which does
        // not cast to Codable; round-trip explicitly so a saved "Infinity" or
        // "NaN" scalar restores to its float value
        try await setAndNotifySubscribers(object: object, reencodeAsValidJSONObject(string))
      } else if let codableValue = jsonValue as? Codable {
        // Value is a non-JSON Codable type and input conforms to Codable —
        // round-trip through JSONEncoder to decode as Value
        try await setAndNotifySubscribers(
          object: object,
          reencodeAsValidJSONObject(codableValue)
        )
      } else if JSONSerialization.isValidJSONObject(jsonValue) {
        // Value is a non-JSON Codable type and input is a Foundation container
        // (e.g. NSDictionary/NSArray from a JSONSerialization round-trip that
        // doesn't conform to Codable) — serialize to JSON data then decode
        let data = try JSONSerialization.data(withJSONObject: jsonValue)
        let decoded = try _jsonDecoder().decode(Value.self, from: data)
        await setAndNotifySubscribers(object: object, decoded)
      } else if Value.self is any RawRepresentable.Type,
                let jsonValue = jsonValue as? Int
      {
        // Value is a RawRepresentable and input is an integer — needed because
        // NSNumber (from JSONSerialization) doesn't conform to Codable but does
        // bridge to Int
        try await setAndNotifySubscribers(
          object: object,
          reencodeAsValidJSONObject(jsonValue)
        )
      } else {
        guard let newValue = jsonValue as? Value else {
          throw Ocp1Error.status(.badFormat)
        }
        await setAndNotifySubscribers(object: object, newValue)
      }
    }
  }
  #endif

  private func notifySubscribers(object: OcaRoot, _ newValue: Value) async throws {
    let event = OcaEvent(emitterONo: object.objectNumber, eventID: OcaPropertyChangedEventID)
    let parameters = OcaPropertyChangedEventData<Value>(
      propertyID: propertyID,
      propertyValue: newValue,
      changeType: .currentChanged
    )

    try await object.deviceDelegate?.notifySubscribers(
      event,
      parameters: parameters
    )
  }

  public static subscript<T: OcaRoot>(
    _enclosingInstance object: T,
    wrapped wrappedKeyPath: ReferenceWritableKeyPath<T, Value>,
    storage storageKeyPath: ReferenceWritableKeyPath<T, Self>
  ) -> Value {
    get {
      object[keyPath: storageKeyPath].get()
    }
    // NOTE: Spawns an unstructured Task because Swift property wrapper
    // subscript setters cannot be async. Notifications may arrive out of
    // order under rapid successive sets.
    set {
      let property = object[keyPath: storageKeyPath]
      guard newValue != property.subject.value else { return }
      property.subject.send(newValue)

      Task {
        try? await property.notifySubscribers(object: object, newValue)
      }
    }
  }
}

extension OcaDevicePropertyRepresentable {
  func _forward(to remoteObject: SwiftOCA.OcaRoot) async throws {
    guard let encodedValue: Data = try? Ocp1Encoder().encode(wrappedValue) else { return }
    let eventData = OcaAnyPropertyChangedEventData(
      propertyID: propertyID,
      propertyValue: encodedValue,
      changeType: .currentChanged
    )
    let event = OcaEvent(
      emitterONo: remoteObject.objectNumber,
      eventID: OcaPropertyChangedEventID
    )
    try await remoteObject.forward(event: event, eventData: eventData)
  }
}
