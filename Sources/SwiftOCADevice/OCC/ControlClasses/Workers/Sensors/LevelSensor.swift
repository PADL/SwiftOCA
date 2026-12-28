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

@_spi(SwiftOCAPrivate)
import SwiftOCA

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

@OcaDeviceClass
open class OcaLevelSensor: OcaSensor {
  override open class var classID: OcaClassID { OcaClassID("1.1.2.2") }

  // because Codable is so inefficient, open code this
  private var _value: OcaDB = -144.0
  private var _range: ClosedRange<OcaDB> = -144.0...0.0

  @OcaDeviceMethod(SwiftOCA.OcaLevelSensor.Methods.getReading)
  func getReading(from controller: any OcaController) -> OcaBoundedPropertyValue<OcaDB> {
    OcaBoundedPropertyValue<OcaDB>(value: _value, in: _range)
  }

  private func _enqueueReading() {
    enqueueChange { [self, reading = _value] in
      guard reading == _value else { return }
      try? await _send(reading)
    }
  }

  /// Every reading is sent from here: `send(propertyID:value:changeType:)` would use `Codable`.
  private func _send(_ reading: OcaDB) async throws {
    let event = OcaEvent(emitterONo: objectNumber, eventID: OcaPropertyChangedEventID)
    let parameters = OcaPropertyChangedEventData<OcaDB>(
      propertyID: OcaPropertyID(defLevel: 4, propertyIndex: 1),
      propertyValue: reading,
      changeType: .currentChanged
    )

    let encodedParameters = Data(ocp1ByteCount: parameters.encodedSize) {
      parameters.encode(into: &$0)
    }

    try await deviceDelegate?.notifySubscribers(
      event,
      parameters: encodedParameters,
      value: parameters
    )
  }

  private func _valueDidChange(_ newValue: OcaDB) async throws {
    guard deviceDelegate != nil else {
      throw Ocp1Error.notConnected
    }

    guard beginSendingChange() else { return _enqueueReading() }
    defer { endSendingChange() }

    try await _send(newValue)
  }

  // for API compatibility, but prefer to use update(reading:) to set value
  public var reading: OcaBoundedPropertyValue<OcaDB> {
    get {
      OcaBoundedPropertyValue(value: _value, in: _range)
    }
    set {
      let valueDidChange = newValue.value != _value
      _value = newValue.value
      _range = newValue.range
      if valueDidChange { _enqueueReading() }
    }
  }

  public func update(reading newValue: OcaDB, alwaysNotifySubscribers: Bool = false) async throws {
    let valueDidChange = newValue != _value
    _value = newValue
    if valueDidChange || alwaysNotifySubscribers {
      try await _valueDidChange(newValue)
    }
  }
}
