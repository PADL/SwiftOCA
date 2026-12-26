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

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

private extension OcaRoot {
  var _controlProtocol: OcaControlProtocol {
    connectionDelegate?.controlProtocol ?? .ocp1
  }

  func sendCommand(
    methodID: OcaMethodID,
    parameters: OcaParameters
  ) async throws {
    guard let connectionDelegate else { throw Ocp1Error.noConnectionDelegate }
    let command = Ocp1Command(
      commandSize: 0,
      targetONo: objectNumber,
      methodID: methodID,
      parameters: parameters
    )
    try await connectionDelegate.sendCommand(command)
  }

  func sendCommandRrq(
    methodID: OcaMethodID,
    parameters: OcaParameters,
    responseParameterCount: OcaUint8
  ) async throws -> OcaParameters {
    let response = try await sendCommandRrq(methodID: methodID, parameters: parameters)
    guard response.statusCode == .ok else {
      throw Ocp1Error.status(response.statusCode)
    }
    if response.parameters.format == .ocp1 {
      guard response.parameters.parameterCount == responseParameterCount else {
        throw Ocp1Error.responseParameterOutOfRange
      }
    }
    return response.parameters
  }

  /// Encodes `parameters` for the connection's protocol. `parameterNames` names them
  /// on OCP.2 (see `Ocp2Encoder.encodeParameters`) and is ignored on OCP.1.
  func encodeParameters(
    _ parameters: some Encodable,
    parameterCount: OcaUint8? = nil,
    parameterNames: [String]? = nil,
    userInfo: [CodingUserInfoKey: Any]? = nil
  ) throws -> OcaParameters {
    try OcaParameters(
      encoding: parameters,
      format: _controlProtocol.parameterFormat,
      parameterCount: parameterCount,
      parameterNames: parameterNames,
      userInfo: userInfo
    )
  }
}

package extension OcaParameters {
  /// `parameters` encoded in `format`. `parameterNames` is as for
  /// `Ocp2Encoder.encodeParameters`, and ignored on OCP.1.
  init(
    encoding parameters: some Encodable,
    format: OcaParameterFormat,
    parameterCount: OcaUint8? = nil,
    parameterNames: [String]? = nil,
    userInfo: [CodingUserInfoKey: Any]? = nil
  ) throws {
    switch format {
    case .ocp1:
      var encoder = Ocp1Encoder()
      if let userInfo { encoder.userInfo = userInfo }
      try self.init(
        parameterCount: parameterCount ?? _ocp1ParameterCount(type: type(of: parameters)),
        parameterData: encoder.encode(parameters)
      )
    case .ocp2:
      #if NonEmbeddedBuild
      var encoder = Ocp2Encoder()
      if let userInfo { encoder.userInfo = userInfo }
      try self.init(
        ocp2Parameters: encoder.encodeParameters(parameters, parameterNames: parameterNames)
      )
      #else
      throw Ocp1Error.unsupportedControlProtocol
      #endif
    }
  }

  /// The parameters as a `type`, from the format they are in.
  func decode<T: Decodable>(
    _ type: T.Type,
    parameterNames: [String]? = nil,
    userInfo: [CodingUserInfoKey: Any]? = nil
  ) throws -> T {
    switch format {
    case .ocp1:
      var decoder = Ocp1Decoder()
      if let userInfo { decoder.userInfo = userInfo }
      return try decoder.decode(type, from: parameterData)
    case .ocp2:
      #if NonEmbeddedBuild
      var decoder = Ocp2Decoder()
      if let userInfo { decoder.userInfo = userInfo }
      return try decoder.decodeParameters(
        type,
        from: ocp2Parameters,
        parameterNames: parameterNames
      )
      #else
      throw Ocp1Error.unsupportedControlProtocol
      #endif
    }
  }
}

public extension OcaRoot {
  /// Send a command, not expecting a response.
  ///
  /// `parameterNames` names the parameters on an OCP.2 connection: one name per
  /// stored property of a parameter record, or a single name for a scalar. Names not
  /// supplied are derived from the Swift field names (`Ocp2Naming`).
  final func sendCommand<T: Encodable>(
    methodID: OcaMethodID,
    parameterCount: OcaUint8? = nil,
    parameters: T,
    parameterNames: [String]? = nil,
    userInfo: [CodingUserInfoKey: Any]? = nil
  ) async throws {
    let parameters = try encodeParameters(
      parameters,
      parameterCount: parameterCount,
      parameterNames: parameterNames,
      userInfo: userInfo
    )
    try await sendCommand(methodID: methodID, parameters: parameters)
  }
}

public extension OcaRoot {
  struct Placeholder: Codable {
    public init() {}
  }

  /// Send a command and decode its response. `parameterNames` is as for
  /// `sendCommand`. The response is matched by name, so `responseNames` is needed only
  /// where the response record's field names differ from the model's (a bounded
  /// property's `Gain`, `minGain`, `maxGain`).
  final func sendCommandRrq<T: Encodable, U: Decodable>(
    methodID: OcaMethodID,
    parameters: T = Placeholder(),
    parameterNames: [String]? = nil,
    responseNames: [String]? = nil,
    userInfo: [CodingUserInfoKey: Any]? = nil
  ) async throws -> U {
    let parameters = try encodeParameters(
      parameters,
      parameterNames: parameterNames,
      userInfo: userInfo
    )
    let response = try await sendCommandRrq(
      methodID: methodID,
      parameters: parameters,
      responseParameterCount: _ocp1ParameterCount(type: U.self)
    )
    return try response.decode(U.self, parameterNames: responseNames, userInfo: userInfo)
  }

  final func sendCommandRrq<T: Encodable>(
    methodID: OcaMethodID,
    parameters: T,
    parameterNames: [String]? = nil,
    userInfo: [CodingUserInfoKey: Any]? = nil
  ) async throws {
    let parameters = try encodeParameters(
      parameters,
      parameterNames: parameterNames,
      userInfo: userInfo
    )
    _ = try await sendCommandRrq(
      methodID: methodID,
      parameters: parameters,
      responseParameterCount: 0
    )
  }

  final func sendCommandRrq(
    methodID: OcaMethodID
  ) async throws {
    _ = try await sendCommandRrq(
      methodID: methodID,
      parameters: OcaParameters(),
      responseParameterCount: 0
    )
  }
}

public extension OcaRoot {
  /// Sends `method` with `parameters` and decodes its result. The descriptor supplies
  /// the ID and the OCP.2 names, so a method's body is this one call; `userInfo` reaches
  /// the coders, for a result that decodes by what was asked for.
  final func invoke<Parameters: Encodable, Result: Decodable>(
    _ method: OcaMethodDescriptor<Parameters, Result>,
    _ parameters: Parameters,
    userInfo: [CodingUserInfoKey: Any]? = nil
  ) async throws -> Result {
    try await _invoke(method.erased, parameters, Result.self, userInfo) as! Result
  }

  final func invoke<Parameters: Encodable>(
    _ method: OcaMethodDescriptor<Parameters, Void>,
    _ parameters: Parameters
  ) async throws {
    _ = try await _invoke(method.erased, parameters, nil, nil)
  }

  final func invoke<Result: Decodable>(
    _ method: OcaMethodDescriptor<Void, Result>,
    userInfo: [CodingUserInfoKey: Any]? = nil
  ) async throws -> Result {
    try await _invoke(method.erased, nil, Result.self, userInfo) as! Result
  }

  final func invoke(_ method: OcaMethodDescriptor<Void, Void>) async throws {
    _ = try await _invoke(method.erased, nil, nil, nil)
  }
}

private extension OcaRoot {
  /// One encoder and one decoder for every method, opened through the existentials,
  /// rather than a specialisation of each in every method's body.
  @inline(never)
  func _invoke(
    _ method: OcaAnyMethodDescriptor,
    _ parameters: (any Encodable)?,
    _ result: (any Decodable.Type)?,
    _ userInfo: [CodingUserInfoKey: Any]?
  ) async throws -> Any? {
    let encoded = try parameters.map {
      try encodeParameters($0, parameterNames: method.parameterNames, userInfo: userInfo)
    } ?? OcaParameters()
    let response = try await sendCommandRrq(
      methodID: method.methodID,
      parameters: encoded,
      responseParameterCount: result.map { _ocp1ParameterCount(type: $0) } ?? 0
    )
    guard let result else { return nil }
    return try response.decode(result, parameterNames: method.resultNames, userInfo: userInfo)
  }
}

public extension OcaRoot {
  /// Send pre-encoded parameters; they must be in the connection's format.
  final func sendCommandRrq(
    methodID: OcaMethodID,
    parameters: OcaParameters
  ) async throws -> Ocp1Response {
    guard let connectionDelegate else { throw Ocp1Error.noConnectionDelegate }
    guard parameters.isEmpty || parameters.format == connectionDelegate.controlProtocol.parameterFormat
    else {
      throw Ocp1Error.unsupportedControlProtocol
    }

    let command = Ocp1Command(
      commandSize: 0,
      targetONo: objectNumber,
      methodID: methodID,
      parameters: parameters
    )
    return try await connectionDelegate.sendCommandRrq(command)
  }

  // public for FlutterSwiftOCA to use; OCP.1-encoded parameters only
  final func sendCommandRrq(
    methodID: OcaMethodID,
    parameterCount: OcaUint8,
    parameterData: Data
  ) async throws -> Ocp1Response {
    try await sendCommandRrq(
      methodID: methodID,
      parameters: OcaParameters(parameterCount: parameterCount, parameterData: parameterData)
    )
  }
}
