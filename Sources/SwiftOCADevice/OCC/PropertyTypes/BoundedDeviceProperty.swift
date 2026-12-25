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

@preconcurrency
import AsyncExtensions
#if canImport(FoundationEssentials) && !NonEmbeddedBuild
import FoundationEssentials
#else
import Foundation
#endif
@_spi(SwiftOCAPrivate)
import SwiftOCA

/// What tells a bounded property apart, for introspection.
protocol _OcaBoundedDevicePropertyRepresentable {}

@propertyWrapper
public struct OcaBoundedDeviceProperty<
  Value: Codable &
    Comparable & Sendable
>: OcaDevicePropertyRepresentable, Sendable {
  fileprivate var storage: Property

  public var propertyID: OcaPropertyID { storage.propertyID }
  public var getMethodID: OcaMethodID? { storage.getMethodID }
  public var setMethodID: OcaMethodID? { storage.setMethodID }

  public typealias Property = OcaDeviceProperty<OcaBoundedPropertyValue<Value>>

  public var wrappedValue: OcaBoundedPropertyValue<Value> {
    get { storage.subject.value }
    nonmutating set { fatalError() }
  }

  public var projectedValue: AnyAsyncSequence<Value> {
    async.map(\.value).eraseToAnyAsyncSequence()
  }

  var subject: AsyncCurrentValueSubject<OcaBoundedPropertyValue<Value>> {
    storage.subject
  }

  public init(
    wrappedValue: OcaBoundedPropertyValue<Value>,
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
    storage = OcaDeviceProperty(
      wrappedValue: wrappedValue,
      propertyID: propertyID,
      getMethodID: getMethodID,
      setMethodID: setMethodID,
      ocp2GetName: ocp2GetName,
      ocp2SetName: ocp2SetName
    )
  }

  public var ocp2GetName: String? { storage.ocp2GetName }
  public var ocp2SetName: String? { storage.ocp2SetName }

  func getResponse(for controller: any OcaController, names: [String]?) async throws
    -> Ocp1Response
  {
    try await storage.getResponse(for: controller, names: names)
  }

  /// `Gain`, `minGain`, `maxGain`
  func responseNames(propertyName: String) -> [String] {
    Ocp2Naming.boundedWireNames(getName(propertyName: propertyName))
  }

  /// the value alone: its bounds are the wrapper's, not something a controller sets
  var valueType: any (Codable & Sendable).Type { Value.self }

  #if NonEmbeddedBuild
  func getJsonValue() throws -> any Sendable {
    // a gain's range is commonly bounded by -inf dB, which JSON cannot encode
    let valueDict: [String: any Sendable] =
      ["v": _jsonNonFiniteSafe(storage.subject.value.value),
       "l": _jsonNonFiniteSafe(storage.subject.value.range.lowerBound),
       "u": _jsonNonFiniteSafe(storage.subject.value.range.upperBound)]

    return valueDict
  }
  #endif

  private func setAndNotifySubscribers(
    object: OcaRoot,
    _ newValue: OcaBoundedPropertyValue<Value>
  ) async {
    guard newValue != storage.subject.value else { return }
    storage.subject.send(newValue)
    try? await notifySubscribers(object: object, newValue.value)
  }

  #if NonEmbeddedBuild
  func set(object: OcaRoot, jsonValue: Any, device: OcaDevice) async throws {
    let valueDict: [String: Value]
    if let dict = jsonValue as? [String: Value] {
      valueDict = dict
    } else if JSONSerialization.isValidJSONObject(jsonValue) {
      let data = try JSONSerialization.data(withJSONObject: jsonValue)
      valueDict = try _jsonDecoder().decode([String: Value].self, from: data)
    } else {
      throw Ocp1Error.status(.badFormat)
    }

    let value = valueDict["v"]
    let lowerBound = valueDict["l"]
    let upperBound = valueDict["u"]
    guard let value,
          let lowerBound,
          let upperBound,
          lowerBound <= upperBound
    else {
      throw Ocp1Error.status(.badFormat)
    }

    // matches the OCP.1 set path's _validate: reject a current value outside
    // the incoming bounds (this also rejects NaN, which fails every comparison)
    guard value >= lowerBound, value <= upperBound else {
      throw Ocp1Error.status(.parameterOutOfRange)
    }

    await setAndNotifySubscribers(
      object: object,
      OcaBoundedPropertyValue<Value>(value: value, in: lowerBound...upperBound)
    )
  }
  #endif

  private func _validate(value: Value) throws {
    // NaN is neither below the range nor above it, but is not in it
    guard storage.wrappedValue.range.contains(value) else {
      throw Ocp1Error.status(.parameterOutOfRange)
    }
  }

  func set(object: OcaRoot, command: Ocp1Command) async throws {
    let value: Value = try object.decodeCommand(command)
    try _validate(value: value)
    await setAndNotifySubscribers(
      object: object,
      OcaBoundedPropertyValue<Value>(value: value, in: storage.wrappedValue.range)
    )
  }

  func set(
    object: OcaRoot,
    eventData: OcaPropertyChangedEventData<OcaBoundedPropertyValue<Value>>
  ) async throws {
    switch eventData.changeType {
    case .currentChanged:
      try _validate(value: eventData.propertyValue.value)
      await setAndNotifySubscribers(object: object, eventData.propertyValue)
    case .minChanged:
      fallthrough // TODO: implement
    case .maxChanged:
      fallthrough // TODO: implement
    default:
      throw Ocp1Error.unhandledEvent
    }
  }

  /// Handle type-erased event data by decoding the inner value and wrapping it
  /// with the current bounds. Notifications always contain the inner value only
  /// (not the full `OcaBoundedPropertyValue`).
  func set(
    object: OcaRoot,
    eventData typeErasedEventData: OcaAnyPropertyChangedEventData
  ) async throws {
    let innerEventData = try OcaPropertyChangedEventData<Value>(
      eventData: typeErasedEventData
    )
    let bounded = OcaBoundedPropertyValue<Value>(
      value: innerEventData.propertyValue,
      in: storage.wrappedValue.range
    )
    try await set(
      object: object,
      eventData: OcaPropertyChangedEventData<OcaBoundedPropertyValue<Value>>(
        propertyID: innerEventData.propertyID,
        propertyValue: bounded,
        changeType: innerEventData.changeType
      )
    )
  }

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
    wrapped wrappedKeyPath: ReferenceWritableKeyPath<T, OcaBoundedPropertyValue<Value>>,
    storage storageKeyPath: ReferenceWritableKeyPath<T, Self>
  ) -> OcaBoundedPropertyValue<Value> {
    get {
      object[keyPath: storageKeyPath].storage.get()
    }
    // NOTE: as for OcaDeviceProperty, the value is stored at once so that a read
    // straight after the set sees it; only the notification needs the Task.
    set {
      let property = object[keyPath: storageKeyPath]
      guard newValue != property.storage.subject.value else { return }
      property.storage.subject.send(newValue)

      Task {
        try? await property.notifySubscribers(object: object, newValue.value)
      }
    }
  }
}

extension OcaBoundedDeviceProperty: _OcaBoundedDevicePropertyRepresentable {}
