//
// Copyright (c) 2027 PADL Software Pty Ltd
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

/// The TimeDeliveryParameters of an `OcaTimeSource` that uses PTP. AES70-21 Clause 11.1.4 defines
/// them as a JSON object whose names are the dataset and parameter names from RFC 8575, or `_OCA`
/// names for what RFC 8575 does not have. `_PADL` names are for what AES70-21 does not have either.
///
/// A parameter that is `nil` is left out of the record.
public struct Aes67PtpParameters: Codable, Equatable, Sendable {
  /// The PTP profile for media applications in AES67 Annex A, as `profileID` and `profileVersion`.
  public static let mediaProfileID: OcaString = "00-0B-5E-00-01-00"
  public static let mediaProfileVersion: OcaString = "1.0"

  /// The PTP domain that SMPTE ST 2059-2, and so ST 2110, uses by default.
  public static let st2110DomainNumber: OcaUint8 = 127

  public var ieee1588Version: OcaString?
  /// The active PTP profile, for example 00-0B-5E-00-01-00.
  public var profileID: OcaString?
  public var profileVersion: OcaString?
  /// The clock identity of the current grandmaster, for example 00-11-22-FF-FE-33-44-55.
  public var grandmasterIdentity: OcaString?
  public var domainNumber: OcaUint8?
  /// Whether the device never becomes the PTP master.
  public var slaveOnly: OcaBoolean?
  public var clockClass: OcaUint8?
  /// The DSCP of the PTP event messages that the device sends, from 0 to 63. AES67 recommends 46.
  /// LinuxPTP has the same name for it.
  public var dscpEvent: OcaUint8?

  enum CodingKeys: String, CodingKey, CaseIterable {
    case ieee1588Version = "_OCA.IEEE1588Version"
    case profileID = "_OCA.ProfileID"
    case profileVersion = "_OCA.ProfileVersion"
    case grandmasterIdentity = "parentDS.grandmaster-identity"
    case domainNumber = "defaultDS.domain-number"
    case slaveOnly = "defaultDS.slave-only"
    case clockClass = "defaultDS.clock-quality.clock-class"
    case dscpEvent = "_PADL.dscp_event"
  }

  public init(
    ieee1588Version: OcaString? = "2008",
    profileID: OcaString? = Self.mediaProfileID,
    profileVersion: OcaString? = Self.mediaProfileVersion,
    grandmasterIdentity: OcaString? = nil,
    domainNumber: OcaUint8? = 0,
    slaveOnly: OcaBoolean? = nil,
    clockClass: OcaUint8? = nil,
    dscpEvent: OcaUint8? = nil
  ) {
    self.ieee1588Version = ieee1588Version
    self.profileID = profileID
    self.profileVersion = profileVersion
    self.grandmasterIdentity = grandmasterIdentity
    self.domainNumber = domainNumber
    self.slaveOnly = slaveOnly
    self.clockClass = clockClass
    self.dscpEvent = dscpEvent
  }

  /// Reads a device's record. Parameters that are not listed above are ignored, because a device
  /// may add others.
  public init(record: OcaParameterRecord) throws {
    self = try JSONDecoder().decode(Self.self, from: Data(record.utf8))
  }

  /// The record, with its names sorted, so that equal parameters always have the same record.
  public var record: OcaParameterRecord {
    get throws {
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      return try String(decoding: encoder.encode(self), as: UTF8.self)
    }
  }

  /// Returns these parameters with the domain number, slave only and DSCP from a record that a
  /// controller has sent. A parameter that the record leaves out does not change. The others are read-only and
  /// ignored, so that a controller can read the record, change it and send it back.
  ///
  /// Throws `parameterError` if the record is not valid, or has a parameter that is not listed
  /// above. The caller decides which values the device supports.
  public func applying(_ record: OcaParameterRecord) throws -> Self {
    guard let names = try? JSONDecoder().decode(
      [String: AnyParameter].self,
      from: Data(record.utf8)
    ),
      names.keys.allSatisfy({ CodingKeys(rawValue: $0) != nil }),
      let new = try? Self(record: record)
    else { throw Ocp1Error.status(.parameterError) }
    var parameters = self
    parameters.domainNumber = new.domainNumber ?? domainNumber
    parameters.slaveOnly = new.slaveOnly ?? slaveOnly
    parameters.dscpEvent = new.dscpEvent ?? dscpEvent
    return parameters
  }

  /// A clock identity in the format that `grandmasterIdentity` uses.
  public static func clockIdentity(_ identity: OcaUint64) -> OcaString {
    withUnsafeBytes(of: identity.bigEndian) { octets in
      octets.map { ($0 < 16 ? "0" : "") + String($0, radix: 16, uppercase: true) }
        .joined(separator: "-")
    }
  }

  /// Any JSON value, for when only the names matter.
  private struct AnyParameter: Decodable {
    init(from decoder: any Decoder) throws {}
  }
}
