//
// Copyright (c) 2026 PADL Software Pty Ltd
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
@_spi(SwiftOCAPrivate) import SwiftOCA
import SwiftOCADevice

/// Translates messages to and from the objects of a class between OCP.1 and OCP.2.
///
/// OCP.1's parameters are values in order, and OCP.2's have names, so neither says enough to
/// give the other. A message is decoded as the types that the controller's class declares,
/// and encoded again, so a method, property or event that the class lacks is not translated.
package struct MessageTranslator: Sendable {
  private typealias WireType = any (Codable & Sendable).Type

  package let type: SwiftOCA.OcaRoot.Type
  private let methods: [OcaMethodID: OcaAnyMethodDescriptor]
  private let changedEventDataTypes: [OcaPropertyID: WireType]
  private let eventDataTypes: [OcaEventID: WireType]

  package init(_ type: SwiftOCA.OcaRoot.Type) {
    self.type = type
    // of no device: a property's names and types are known only from an object
    let object = type.init(objectNumber: OcaInvalidONo)
    let properties = type.propertyKeyPaths.compactMap { name, keyPath in
      (object[keyPath: keyPath] as? any OcaPropertySubjectRepresentable).map { (name, $0) }
    }
    var methods = type.methodDescriptors
    if type is SwiftOCA.OcaDeviceManager.Type {
      methods.append(Self.setResetKey)
    }
    // a declared method stands in for a property's accessor, as it does in a device
    methods = properties.flatMap { $1._accessorDescriptors(object, name: $0) } + methods

    self.methods = Dictionary(methods.map { ($0.methodID, $0) }) { _, last in last }
    changedEventDataTypes = Dictionary(
      properties.flatMap { _, property in
        property.propertyIDs.map { ($0, property._wireTypes.event) }
      }
    ) { _, last in last }
    eventDataTypes = type.eventDataTypes
  }

  /// The class does not describe this method, as its key is a tuple.
  private static let setResetKey = OcaAnyMethodDescriptor(
    methodID: OcaMethodID("3.14"),
    name: "SetResetKey",
    parametersType: SwiftOCA.OcaDeviceManager.SetResetKeyParameters.self,
    resultType: nil,
    parameterNames: nil,
    resultNames: nil,
    isDescribed: false
  )

  private func method(_ methodID: OcaMethodID) throws -> OcaAnyMethodDescriptor {
    guard let method = methods[methodID] else {
      throw Ocp1Error.status(.notImplemented)
    }
    return method
  }

  /// `command` with its parameters in `format`. The error is the status to answer with, as a
  /// device would, if there is no such method or its parameters are wrong.
  package func translate(
    _ command: Ocp1Command,
    to format: OcaParameterFormat
  ) throws -> Ocp1Command {
    let method = try method(command.methodID)
    var parameters = OcaParameters()
    if let type = method.parametersType {
      do {
        parameters = try OcaParameters(
          encoding: Self.decodeParameters(command, type, names: method.parameterNames),
          format: format,
          parameterNames: method.parameterNames
        )
      } catch let Ocp1Error.status(status) {
        throw Ocp1Error.status(status)
      } catch Ocp1Error.nilNotEncodable {
        throw Ocp1Error.status(.parameterError)
      } catch {
        // more than OCP.1 can count, such as a string of over 65535 characters
        throw Ocp1Error.status(.parameterOutOfRange)
      }
    } else if !command.parameters.isEmpty {
      throw Ocp1Error.status(.parameterOutOfRange)
    }
    return Ocp1Command(
      handle: command.handle,
      targetONo: command.targetONo,
      methodID: command.methodID,
      parameters: parameters
    )
  }

  /// `response`, which answers `command` in whichever format, with its parameters in `format`.
  /// OCP.1 has no encoding for no value, so there a method without one is not implemented,
  /// as in a device.
  package func translate(
    _ response: Ocp1Response,
    answering command: Ocp1Command,
    to format: OcaParameterFormat
  ) throws -> Ocp1Response {
    let method = try method(command.methodID)
    var parameters = OcaParameters()
    // only a method that succeeds has a result
    if response.statusCode == .ok {
      let count = method.resultType.map { _ocp1ParameterCount(type: $0) } ?? 0
      guard response.parameters.format != .ocp1 || response.parameters.parameterCount == count
      else {
        throw Ocp1Error.responseParameterOutOfRange
      }
      if let type = method.resultType {
        // the class may not say that there can be no value, so look before decoding it
        if format == .ocp1, let values = response.parameters.ocp2Parameters?.values,
           !values.isEmpty, values.allSatisfy({ $0 is NSNull })
        {
          return Ocp1Response(handle: response.handle, statusCode: .notImplemented)
        }
        let flags = try resultFlags(command, method)
        var result = try response.parameters.decode(
          type,
          parameterNames: method.resultNames,
          userInfo: flags.map { [OcaObjectSearchResult.FlagsUserInfoKey: $0] }
        )
        if let flags, let results = result as? [OcaObjectSearchResult] {
          result = try results.map { try $0.completed(for: flags) }
        }
        parameters = try OcaParameters(
          encoding: result,
          format: format,
          parameterNames: method.resultNames
        )
      }
    }
    return Ocp1Response(
      handle: response.handle,
      statusCode: response.statusCode,
      parameters: parameters
    )
  }

  /// The data of `event` in `format`.
  package func translate(
    _ eventData: OcaEncodedEventData,
    event: OcaEvent,
    to format: OcaParameterFormat
  ) throws -> OcaEncodedEventData {
    let type: WireType? = if event.eventID == OcaPropertyChangedEventID {
      try changedEventDataTypes[OcaEventDataCoding.propertyID(from: eventData)]
    } else {
      eventDataTypes[event.eventID]
    }
    guard let type else { throw Ocp1Error.unhandledEvent }
    if eventData.isEmpty, type == OcaEmptyEventData.self {
      return try OcaEncodedEventData(Data(), format: format)
    }
    return try OcaEventDataCoding.encodeEventData(
      OcaEventDataCoding.decode(type, from: eventData),
      format: format
    )
  }

  private static func decodeParameters<T: Codable & Sendable>(
    _ command: Ocp1Command,
    _: T.Type,
    names: [String]?
  ) throws -> any Codable & Sendable {
    let parameters: T = try SwiftOCADevice.OcaRoot.decodeCommand(command, names: names)
    return parameters
  }

  /// Which fields a search asked for, as OCP.1 does not say which its results have; `nil` for
  /// any other command.
  private func resultFlags(
    _ command: Ocp1Command,
    _ method: OcaAnyMethodDescriptor
  ) throws -> OcaActionObjectSearchResultFlags? {
    guard let type = method.parametersType, type is any OcaObjectSearchParameters.Type,
          let search = try Self.decodeParameters(command, type, names: method.parameterNames)
          as? any OcaObjectSearchParameters
    else {
      return nil
    }
    return search.resultFlags
  }
}

private extension OcaObjectSearchResult {
  /// The result with every field that `flags` asks for, as OCP.1 needs, which would take the
  /// next field for one left out. A device may leave out the label of an object without one.
  func completed(for flags: OcaActionObjectSearchResultFlags) throws -> Self {
    guard oNo != nil || !flags.contains(.oNo),
          classIdentification != nil || !flags.contains(.classIdentification),
          containerPath != nil || !flags.contains(.containerPath),
          role != nil || !flags.contains(.role)
    else {
      throw Ocp1Error.status(.badFormat)
    }
    return Self(
      oNo: oNo,
      classIdentification: classIdentification,
      containerPath: containerPath,
      role: role,
      label: label ?? (flags.contains(.label) ? "" : nil)
    )
  }
}
#endif
