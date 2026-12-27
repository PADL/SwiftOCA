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
@testable @_spi(SwiftOCAPrivate) import SwiftOCA
@testable @_spi(SwiftOCAPrivate) import SwiftOCADevice
import SwiftOCAProxy
@preconcurrency import XCTest

final class MessageTranslatorTests: XCTestCase {
  private typealias WireType = any (Codable & Sendable).Type

  // MARK: - every method and event

  /// What OCP.1 says of every method and event of every class is what it says after being
  /// translated to OCP.2 and back.
  func testEveryMethodAndEventSurvivesARoundTrip() async throws {
    var random = SampleBytes(seed: 1)
    var translated = 0
    var unsampled = Set<String>()
    let classes = await SwiftOCA.OcaClassRegistry.shared.registeredClasses
      .sorted { "\($0.key)" < "\($1.key)" }
    for (_, type) in classes {
      let translator = MessageTranslator(type)
      let object = type.init(objectNumber: 4096)
      // in the same order every time, as are the events, as the samples depend on it
      let properties = type.propertyKeyPaths.sorted { $0.key < $1.key }
        .compactMap { name, keyPath in
          (object[keyPath: keyPath] as? any OcaPropertySubjectRepresentable).map { (name, $0) }
        }
      // a declared method may take other parameters than the accessor it stands in for
      let methods = Dictionary(
        (type.methodDescriptors + properties.flatMap { $1._accessorDescriptors(object, name: $0) })
          .map { ($0.methodID, $0) }
      ) { first, _ in first }

      for (_, method) in methods.sorted(by: { "\($0.key)" < "\($1.key)" }) {
        let name = "\(type).\(method.name)"
        var commands = [
          Ocp1Command(targetONo: 4096, methodID: method.methodID, parameters: OcaParameters()),
        ]
        if let parametersType = method.parametersType {
          commands = random.samples(parametersType).map {
            Ocp1Command(targetONo: 4096, methodID: method.methodID, parameters: $0)
          }
          if commands.isEmpty { unsampled.insert("\(name) takes \(parametersType)") }
        }
        for command in commands {
          let ocp2 = try translator.translate(command, to: .ocp2)
          XCTAssertTrue(ocp2.parameters.isEmpty || ocp2.parameters.format == .ocp2, name)
          let ocp1 = try translator.translate(ocp2, to: .ocp1)
          assertSame(ocp1.parameters, command.parameters, "\(name) parameters")
          translated += 1
        }

        // a search's result depends on what the command asks for; it has a test of its own
        guard let resultType = method.resultType, let command = commands.first,
              !(method.parametersType is any OcaObjectSearchParameters.Type)
        else { continue }
        let results = random.samples(resultType)
        if results.isEmpty { unsampled.insert("\(name) returns \(resultType)") }
        for parameters in results {
          let response = Ocp1Response(handle: 7, parameters: parameters)
          let ocp2 = try translator.translate(response, answering: command, to: .ocp2)
          XCTAssertEqual(ocp2.handle, 7)
          let ocp1 = try translator.translate(ocp2, answering: command, to: .ocp1)
          assertSame(ocp1.parameters, parameters, "\(name) result")
          translated += 1
        }
      }

      var events = type.eventDataTypes.sorted { "\($0.key)" < "\($1.key)" }
        .map { ($0, $1, OcaPropertyID?.none) }
      for (_, property) in properties {
        for propertyID in property.propertyIDs {
          events.append((OcaPropertyChangedEventID, property._wireTypes.event, propertyID))
        }
      }
      for (eventID, dataType, propertyID) in events where dataType != OcaEmptyEventData.self {
        let name = "\(type) \(propertyID.map { "property \($0)" } ?? "event \(eventID)")"
        let event = OcaEvent(emitterONo: 4096, eventID: eventID)
        let samples = random.samples(dataType)
        if samples.isEmpty { unsampled.insert(name) }
        for sample in samples {
          var data = sample.parameterData
          if let propertyID { data = try Ocp1Encoder().encode(propertyID) + data.dropFirst(4) }
          let ocp2 = try translator.translate(.ocp1(data), event: event, to: .ocp2)
          let ocp1 = try translator.translate(ocp2, event: event, to: .ocp1)
          XCTAssertEqual(try sorted(ocp1.data), sorted(data), name)
          translated += 1
        }
      }
    }
    print("translated \(translated) messages there and back; no sample of \(unsampled.sorted())")
    XCTAssertEqual(unsampled, [])
  }

  /// A device's answer in one protocol, translated, is its answer in the other: to every
  /// getter, and in status to every other method.
  @OcaDevice
  func testTranslationsAreAsADeviceWouldHaveThem() async throws {
    var random = SampleBytes(seed: 2)
    let device = try await DeviceMethodStatusTests.freshDevice()
    let clients = await SwiftOCA.OcaClassRegistry.shared.registeredClasses
    var (results, statuses) = (0, 0)
    let classes = OcaDeviceClassRegistry.shared.registeredClasses
      .sorted { "\($0.key)" < "\($1.key)" }
    for (identification, type) in classes {
      guard let client = clients.first(where: { $0.key.classID == identification.classID })?.value
      else { continue }
      let translator = MessageTranslator(client)
      let object = try await DeviceMethodStatusTests.makeObject(type, device: device)
      var methods = [OcaMethodID: (parameters: WireType?, isGetter: Bool)]()
      for property in object.devicePropertyDescriptors {
        if let methodID = property.getMethodID { methods[methodID] = (nil, true) }
        if let methodID = property.setMethodID { methods[methodID] = (property.valueType, false) }
      }
      for method in type.deviceMethods where method.isDescribed {
        let (parameters, result) = (method.method.parametersType, method.method.resultType)
        methods[method.methodID] = (parameters, parameters == nil && result != nil)
      }

      for (methodID, (parametersType, isGetter)) in methods
        .sorted(by: { "\($0.key)" < "\($1.key)" })
      {
        let name = "\(type) \(methodID)"
        // OCP.2 has no EV1 subscriptions; the data of parameters is a file with a date; and
        // the second to wait for a lock waits for the first
        let skipped: [OcaClassID: Set<OcaMethodID>] = [
          SwiftOCA.OcaSubscriptionManager.classID: ["3.1", "3.2", "3.5", "3.6"],
          SwiftOCA.OcaBlock.classID: ["3.25"],
          SwiftOCA.OcaLockManager.classID: ["3.1"],
        ]
        if skipped[identification.classID]?.contains(methodID) == true { continue }
        let samples = parametersType.map { random.samples($0) } ?? [OcaParameters()]
        for parameters in samples.prefix(4) {
          // a fresh object for each, as the first may change it
          let command = Ocp1Command(targetONo: 4096, methodID: methodID, parameters: parameters)
          let ocp1 = await answer(
            command,
            from: isGetter ? object
              : try await DeviceMethodStatusTests.makeObject(type, device: device),
            to: .ocp1
          )
          let ocp2 = await answer(
            try translator.translate(command, to: .ocp2),
            from: isGetter ? object
              : try await DeviceMethodStatusTests.makeObject(type, device: device),
            to: .ocp2
          )
          statuses += 1
          guard isGetter, ocp2.statusCode == .ok else {
            XCTAssertEqual(ocp1.statusCode, ocp2.statusCode, name)
            continue
          }
          let back = try translator.translate(ocp2, answering: command, to: .ocp1)
          XCTAssertEqual(back.statusCode, ocp1.statusCode, name)
          assertSame(back.parameters, ocp1.parameters, name)
          results += 1
          // what has no value is null on OCP.2, and not implemented on OCP.1
          guard ocp1.statusCode == .ok else { continue }
          let there = try translator.translate(ocp1, answering: command, to: .ocp2)
          XCTAssertEqual(try json(there.parameters), try json(ocp2.parameters), name)
        }
      }
    }
    print("compared \(results) results and \(statuses) statuses with a device's")
    XCTAssertGreaterThan(results, 100)
  }

  @OcaDevice
  private func answer(
    _ command: Ocp1Command,
    from object: SwiftOCADevice.OcaRoot,
    to controlProtocol: OcaControlProtocol
  ) async -> Ocp1Response {
    do {
      return try await object.handleCommand(
        command,
        from: ProbeController(protocol: controlProtocol)
      )
    } catch let Ocp1Error.status(status) {
      return Ocp1Response(statusCode: status)
    } catch {
      return Ocp1Response(statusCode: .deviceError)
    }
  }

  // MARK: - particular messages

  func testABoundedPropertyHasTheModelsNames() throws {
    let translator = MessageTranslator(SwiftOCA.OcaGain.self)
    let set = Ocp1Command(
      handle: 3,
      targetONo: 4096,
      methodID: "4.2",
      parameters: OcaParameters(ocp2Parameters: ["Gain": -6])
    )
    let command = try translator.translate(set, to: .ocp1)
    XCTAssertEqual(command.handle, 3)
    XCTAssertEqual(command.targetONo, 4096)
    XCTAssertEqual(command.parameters.parameterCount, 1)
    XCTAssertEqual(command.parameters.parameterData, try Ocp1Encoder().encode(OcaDB(-6)))

    let value = OcaBoundedPropertyValue<OcaDB>(value: -6, in: -80...10)
    let response = try translator.translate(
      Ocp1Response(parameters: OcaParameters(encoding: value, format: .ocp1)),
      answering: Ocp1Command(targetONo: 4096, methodID: "4.1", parameters: OcaParameters()),
      to: .ocp2
    )
    XCTAssertEqual(try json(response.parameters), #"{"Gain":-6,"MaxGain":10,"MinGain":-80}"#)
  }

  /// OCP.1 does not say which fields a search's results have: the command does.
  func testASearchResultHasTheFieldsAskedFor() throws {
    let translator = MessageTranslator(SwiftOCA.OcaBlock.self)
    let search = Ocp1Command(
      targetONo: 4096,
      methodID: "3.17",
      parameters: OcaParameters(ocp2Parameters: [
        "SearchName": "Gain", "NameComparisonType": 0, "SearchClassID": [1], "ResultFlags": 8,
      ])
    )
    let results = [OcaObjectSearchResult(
      oNo: nil, classIdentification: nil, containerPath: nil, role: "Gain", label: nil
    )]
    let response = try translator.translate(
      Ocp1Response(parameters: OcaParameters(encoding: results, format: .ocp1)),
      answering: search,
      to: .ocp2
    )
    XCTAssertEqual(try json(response.parameters), #"{"Result":[{"Role":"Gain"}]}"#)
  }

  /// OCP.1 has no way to leave out a field that was asked for.
  func testASearchResultWithoutALabelHasAnEmptyOne() throws {
    let translator = MessageTranslator(SwiftOCA.OcaBlock.self)
    let flags: OcaActionObjectSearchResultFlags = [.role, .label]
    let search = Ocp1Command(
      targetONo: 4096,
      methodID: "3.17",
      parameters: OcaParameters(ocp2Parameters: [
        "SearchName": "", "NameComparisonType": 0, "SearchClassID": [1],
        "ResultFlags": Int(flags.rawValue),
      ])
    )
    func translated(_ results: [[String: Any]]) throws -> [OcaObjectSearchResult] {
      try translator.translate(
        Ocp1Response(parameters: OcaParameters(ocp2Parameters: ["Result": results])),
        answering: search,
        to: .ocp1
      ).parameters.decode(
        [OcaObjectSearchResult].self,
        userInfo: [OcaObjectSearchResult.FlagsUserInfoKey: flags]
      )
    }
    let results = try translated([["Role": "Manager"], ["Role": "Gain", "Label": "Main"]])
    XCTAssertEqual(results.map(\.role), ["Manager", "Gain"])
    XCTAssertEqual(results.map(\.label), ["", "Main"])
    XCTAssertThrowsError(try translated([["Label": "no role"]]))
  }

  func testSetResetKeyIsTranslated() throws {
    let translator = MessageTranslator(SwiftOCA.OcaDeviceManager.self)
    let parameters = SwiftOCA.OcaDeviceManager.SetResetKeyParameters(
      key: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16),
      address: OcaNetworkAddress()
    )
    let command = try Ocp1Command(
      targetONo: OcaDeviceManagerONo,
      methodID: "3.14",
      parameters: OcaParameters(encoding: parameters, format: .ocp1)
    )
    let ocp2 = try translator.translate(command, to: .ocp2)
    XCTAssertEqual(ocp2.parameters.ocp2Parameters.map { Set($0.keys) }, ["Key", "Address"])
    let ocp1 = try translator.translate(ocp2, to: .ocp1)
    XCTAssertEqual(ocp1.parameters.parameterData, command.parameters.parameterData)
  }

  func testAnEventWithoutDataIsTranslated() throws {
    let translator = MessageTranslator(SwiftOCA.OcaIdentificationSensor.self)
    let event = OcaEvent(
      emitterONo: 4096,
      eventID: SwiftOCA.OcaIdentificationSensor.identifyEventID
    )
    let ocp2 = try translator.translate(.ocp1(Data()), event: event, to: .ocp2)
    XCTAssertEqual(ocp2.format, .ocp2)
    XCTAssertTrue(ocp2.isEmpty)
    XCTAssertTrue(try translator.translate(ocp2, event: event, to: .ocp1).isEmpty)
  }

  func testWhatCannotBeTranslatedIsRefused() throws {
    let translator = MessageTranslator(SwiftOCA.OcaGain.self)
    func assertStatus(_ status: OcaStatus, _ methodID: OcaMethodID, _ parameters: OcaParameters) {
      let command = Ocp1Command(targetONo: 4096, methodID: methodID, parameters: parameters)
      XCTAssertThrowsError(try translator.translate(command, to: .ocp1)) {
        XCTAssertEqual($0 as? Ocp1Error, .status(status))
      }
    }
    assertStatus(.notImplemented, "4.99", OcaParameters())
    assertStatus(.parameterOutOfRange, "4.1", OcaParameters(ocp2Parameters: ["Gain": 1]))
    assertStatus(.parameterError, "4.2", OcaParameters(ocp2Parameters: [:]))
    assertStatus(.badFormat, "4.2", OcaParameters(ocp2Parameters: ["Gain": "loud"]))
    let long = String(repeating: "a", count: 70000)
    assertStatus(.parameterOutOfRange, "2.9", OcaParameters(ocp2Parameters: ["Label": long]))

    let getGain = Ocp1Command(targetONo: 4096, methodID: "4.1", parameters: OcaParameters())
    // one value, where there should be three
    let short = OcaParameters(parameterCount: 1, parameterData: Data([0, 0, 0, 0]))
    XCTAssertThrowsError(
      try translator.translate(Ocp1Response(parameters: short), answering: getGain, to: .ocp2)
    )
    let refusal = try translator.translate(
      Ocp1Response(statusCode: .locked),
      answering: getGain,
      to: .ocp2
    )
    XCTAssertEqual(refusal.statusCode, .locked)
    XCTAssertTrue(refusal.parameters.isEmpty)

    let unknown = OcaEvent(emitterONo: 4096, eventID: OcaEventID("4.9"))
    XCTAssertThrowsError(try translator.translate(.ocp1(Data()), event: unknown, to: .ocp2))
  }

  // MARK: - comparison

  private func json(_ parameters: OcaParameters) throws -> String {
    let data = try JSONSerialization.data(
      withJSONObject: parameters.ocp2Parameters ?? [:],
      options: [.sortedKeys, .withoutEscapingSlashes]
    )
    return String(decoding: data, as: UTF8.self)
  }

  /// A map's items have no order, so compare what bytes there are and not where.
  private func sorted(_ data: Data) -> [UInt8] {
    data.sorted()
  }

  private func assertSame(
    _ parameters: OcaParameters,
    _ expected: OcaParameters,
    _ message: String,
    line: UInt = #line
  ) {
    XCTAssertEqual(parameters.parameterCount, expected.parameterCount, message, line: line)
    XCTAssertEqual(
      sorted(parameters.parameterData), sorted(expected.parameterData), message, line: line
    )
  }
}

/// Values of any type that has an OCP.1 encoding, found by decoding random bytes.
private struct SampleBytes {
  private var state: UInt64

  init(seed: UInt64) { state = seed }

  private mutating func next() -> UInt64 {
    // SplitMix64
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }

  /// Several values of `type`, encoded as a method's parameters are.
  mutating func samples(_ type: any (Codable & Sendable).Type) -> [OcaParameters] {
    var samples = [OcaParameters]()
    for attempt in 0..<4000 where samples.count < 4 {
      // small numbers, so that counts are short and enumerations known, but not always, and
      // sometimes few, as a large structure has much to get wrong
      let small: [UInt8] = attempt % 4 == 1 ? [1, 2] : [1, 1, 2, 3, 0x61]
      let zeros: UInt64 = attempt % 4 == 1 ? 40 : 3
      let bytes = (0..<512).map { _ -> UInt8 in
        let value = next()
        guard attempt % 4 != 0 else { return UInt8(truncatingIfNeeded: value) }
        let index = Int(value % (zeros + UInt64(small.count)))
        return index < small.count ? small[index] : 0
      }
      if let sample = try? encoded(type, Data(bytes)) { samples.append(sample) }
    }
    return samples
  }

  private func encoded<T: Codable & Sendable>(_: T.Type, _ data: Data) throws -> OcaParameters {
    let value = try Ocp1Decoder().decode(T.self, from: data)
    // OCP.2 has only one NaN, and does not say how long the rows of an empty matrix are
    let description = String(describing: value)
    guard description.range(of: #"\bs?nan\b|nY: 0,"#, options: .regularExpression) == nil else {
      throw Ocp1Error.status(.badFormat)
    }
    return try OcaParameters(encoding: value, format: .ocp1)
  }
}
#endif
