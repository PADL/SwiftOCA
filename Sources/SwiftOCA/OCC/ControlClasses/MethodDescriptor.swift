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

/// Declares a client method to be the OCA method `methodID`, named `name` in the model,
/// and writes its body, which sends the arguments and returns the decoded result:
///
///     @OcaMethod("2.7", name: "SetPortName", parameters: SetPortNameParameters.self)
///     public func setPortName(id: OcaPortID, name: OcaString) async throws
///
/// The method is `async throws` and has no body. Its descriptor is `Methods.setPortName`,
/// declared by `@OcaClass` on the class, which a device class names to answer it. The
/// descriptor takes no parameters, the one parameter, or a record of several: the
/// `parameters` type where one is shared, else one synthesised from the argument names,
/// as `Methods.SetPortNameParameters`. The body builds it by the arguments' internal
/// names. `parameterNames` and `resultNames` give the OCP.2 names of a single value, or
/// where the model names a record's fields differently. `deprecated` says the model marks
/// the method deprecated.
@attached(body)
public macro OcaMethod(
  _ methodID: String,
  name: String,
  parameters: (any (Codable & Sendable).Type)? = nil,
  parameterNames: [String]? = nil,
  resultNames: [String]? = nil,
  deprecated: Bool = false
) = #externalMacro(module: "SwiftOCAMacros", type: "OcaMethodMacro")

/// Declares a client method whose body is written by hand to be the OCA method
/// `methodID`: its descriptor is `Methods.<method name>` as for `@OcaMethod`, with
/// `parameters` and `result` giving the types where the signature does not.
@attached(peer)
public macro OcaMethodDescriptor(
  _ methodID: String,
  name: String,
  parameters: (any (Codable & Sendable).Type)? = nil,
  parameterNames: [String]? = nil,
  result: (any (Codable & Sendable).Type)? = nil,
  resultNames: [String]? = nil,
  deprecated: Bool = false
) = #externalMacro(module: "SwiftOCAMacros", type: "OcaMethodDescriptorMacro")

/// Gives a client class its `Methods` namespace: the descriptor of each `@OcaMethod` and
/// `@OcaMethodDescriptor` method in the class body, named as the method is; its
/// `methodDescriptors` table: its parent's, then those; and its `propertyKeyPaths` table:
/// its parent's, then the storage of each property declared in the class body. A class
/// that declares a property must have it.
@attached(member, names: named(Methods), named(methodDescriptors), named(propertyKeyPaths))
public macro OcaClass() = #externalMacro(module: "SwiftOCAMacros", type: "OcaClassMacro")

/// A method of a control class as the model declares it: its ID, its name, and the
/// types of its parameters and result. Declared once, by `@OcaMethod` on the client
/// method that sends it, and taken by the device class that answers it.
///
/// `Parameters` is the one OCA parameter, or a record of several; `Result` likewise
/// for the response; `Void` for none. A record's fields name themselves on OCP.2;
/// `parameterNames` and `resultNames` name a scalar, or override a record's names.
public struct OcaMethodDescriptor<Parameters, Result>: Sendable {
  /// The descriptor with the types erased, as a table of methods holds it.
  public let erased: OcaAnyMethodDescriptor

  public var methodID: OcaMethodID { erased.methodID }
  public var name: String { erased.name }

  /// The decoded parameters as their own type, for a device method that takes the
  /// record's fields as separate arguments.
  @inline(__always)
  public func parameters(_ decoded: Any) -> Parameters {
    decoded as! Parameters
  }

  private init(
    _ methodID: OcaMethodID,
    name: String,
    parameters: (any (Codable & Sendable).Type)?,
    parameterNames: [String]?,
    parameterTypeNames: [String]?,
    result: (any (Codable & Sendable).Type)?,
    resultNames: [String]?,
    resultTypeNames: [String]?,
    isDeprecated: Bool
  ) {
    erased = OcaAnyMethodDescriptor(
      methodID: methodID,
      name: name,
      parametersType: parameters,
      resultType: result,
      parameterNames: parameterNames,
      resultNames: resultNames,
      parameterTypeNames: parameterTypeNames,
      resultTypeNames: resultTypeNames,
      isDeprecated: isDeprecated
    )
  }
}

public extension OcaMethodDescriptor where Parameters: Codable & Sendable,
  Result: Codable & Sendable
{
  init(
    _ methodID: OcaMethodID,
    name: String,
    parameterNames: [String]? = nil,
    resultNames: [String]? = nil,
    parameterTypeNames: [String]? = nil,
    resultTypeNames: [String]? = nil,
    isDeprecated: Bool = false
  ) {
    self.init(
      methodID,
      name: name,
      parameters: Parameters.self,
      parameterNames: parameterNames,
      parameterTypeNames: parameterTypeNames,
      result: Result.self,
      resultNames: resultNames,
      resultTypeNames: resultTypeNames,
      isDeprecated: isDeprecated
    )
  }
}

public extension OcaMethodDescriptor where Parameters: Codable & Sendable, Result == Void {
  init(
    _ methodID: OcaMethodID,
    name: String,
    parameterNames: [String]? = nil,
    parameterTypeNames: [String]? = nil,
    isDeprecated: Bool = false
  ) {
    self.init(
      methodID,
      name: name,
      parameters: Parameters.self,
      parameterNames: parameterNames,
      parameterTypeNames: parameterTypeNames,
      result: nil,
      resultNames: nil,
      resultTypeNames: nil,
      isDeprecated: isDeprecated
    )
  }
}

public extension OcaMethodDescriptor where Parameters == Void, Result: Codable & Sendable {
  init(
    _ methodID: OcaMethodID,
    name: String,
    resultNames: [String]? = nil,
    resultTypeNames: [String]? = nil,
    isDeprecated: Bool = false
  ) {
    self.init(
      methodID,
      name: name,
      parameters: nil,
      parameterNames: nil,
      parameterTypeNames: nil,
      result: Result.self,
      resultNames: resultNames,
      resultTypeNames: resultTypeNames,
      isDeprecated: isDeprecated
    )
  }
}

public extension OcaMethodDescriptor where Parameters == Void, Result == Void {
  init(_ methodID: OcaMethodID, name: String, isDeprecated: Bool = false) {
    self.init(
      methodID,
      name: name,
      parameters: nil,
      parameterNames: nil,
      parameterTypeNames: nil,
      result: nil,
      resultNames: nil,
      resultTypeNames: nil,
      isDeprecated: isDeprecated
    )
  }
}

/// One parameter, or one result, of a method: its OCP.2 name and its type.
public struct OcaParameterDescriptor: Sendable {
  public let name: String
  public let type: any (Codable & Sendable).Type
  /// The type as the method's signature writes it, named as AES70 names it, where the
  /// signature says it: `OcaDB` rather than the `Float` it stands for.
  public let typeName: String?
}

/// `OcaMethodDescriptor` with its types erased.
public struct OcaAnyMethodDescriptor: Sendable {
  public let methodID: OcaMethodID
  /// The model's name of the method.
  public let name: String
  /// The parameter record, or the one parameter; nil for none.
  public let parametersType: (any (Codable & Sendable).Type)?
  public let resultType: (any (Codable & Sendable).Type)?
  /// The OCP.2 names given explicitly; a record's fields supply the rest.
  public let parameterNames: [String]?
  public let resultNames: [String]?
  /// Whether `parameters` and `results` say what the method takes and returns. False
  /// only for a raw device method declared without them, which a bridge must not
  /// present as taking nothing.
  public let isDescribed: Bool
  /// The AES70 names of the parameters' and results' types as the signature writes them,
  /// one for each, where `@OcaClass` could read them from it.
  public let parameterTypeNames: [String]?
  public let resultTypeNames: [String]?
  /// The model marks the method deprecated.
  public let isDeprecated: Bool

  public init(
    methodID: OcaMethodID,
    name: String,
    parametersType: (any (Codable & Sendable).Type)?,
    resultType: (any (Codable & Sendable).Type)?,
    parameterNames: [String]?,
    resultNames: [String]?,
    isDescribed: Bool = true,
    parameterTypeNames: [String]? = nil,
    resultTypeNames: [String]? = nil,
    isDeprecated: Bool = false
  ) {
    self.methodID = methodID
    self.name = name
    self.parametersType = parametersType
    self.resultType = resultType
    self.parameterNames = parameterNames
    self.resultNames = resultNames
    self.isDescribed = isDescribed
    self.parameterTypeNames = parameterTypeNames
    self.resultTypeNames = resultTypeNames
    self.isDeprecated = isDeprecated
  }

  /// The parameters as OCP.2 sees them: one per field of a record, else the one value.
  public var parameters: [OcaParameterDescriptor] {
    parametersType.map { describe($0, names: parameterNames, typeNames: parameterTypeNames) } ?? []
  }

  /// Likewise for the response.
  public var results: [OcaParameterDescriptor] {
    resultType.map { describe($0, names: resultNames, typeNames: resultTypeNames) } ?? []
  }

  private func describe(
    _ type: Any.Type,
    names: [String]?,
    typeNames: [String]?
  ) -> [OcaParameterDescriptor] {
    let fields: [(name: String, type: Any.Type)] = if type is OcaParametersReflectable.Type {
      Ocp2Naming.fields(of: type)
    } else {
      [(Ocp2Naming.unnamedParameter, type)]
    }
    let names = Ocp2Naming.parameterNames(explicit: names, fieldNames: fields.map(\.name))
    let typeNames = Self.declaredNames(typeNames, fieldCount: fields.count, isRecord: type is OcaParametersReflectable.Type)
    return zip(names, fields).enumerated().map { index, element in
      let (name, field) = element
      guard let type = erasedCast(field.type, to: DescribedType.self) else {
        preconditionFailure(
          "\(self.name)'s \(name) is a \(field.type), which is not Codable & Sendable"
        )
      }
      return OcaParameterDescriptor(name: name, type: type, typeName: typeNames?[index])
    }
  }
}

@_spi(SwiftOCAPrivate)
public extension OcaAnyMethodDescriptor {
  static func declaredNames(_ names: [String]?, fieldCount: Int, isRecord: Bool) -> [String]? {
    guard let names, names.count == fieldCount, !isRecord || names.count > 1 else { return nil }
    return names
  }
}

private typealias DescribedType = any (Codable & Sendable).Type

/// Kept out of line: the optimiser miscompiles this cast on a specialised metatype
/// (Swift 6.3.3, -O, aarch64).
@inline(never)
private func erasedCast<U>(_ type: Any.Type, to _: U.Type) -> U? {
  type as? U
}
