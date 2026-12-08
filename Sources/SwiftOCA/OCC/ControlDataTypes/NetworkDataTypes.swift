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

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Android)
import Android
#elseif canImport(WinSDK)
import WinSDK
#endif
import SocketAddress

// CM3

public enum OcaNetworkLinkType: OcaUint8, Codable, Sendable, CaseIterable {
  case none = 0
  case ethernetWired = 1
  case ethernetWireless = 2
  case usb = 3
  case serialP2P = 4
}

public enum OcaNetworkMediaProtocol: OcaUint8, Codable, Sendable, CaseIterable {
  case none = 0
  case av3 = 1
  case avbtp = 2
  case dante = 3
  case cobranet = 4
  case aes67 = 5
  case smpteAudio = 6
  case liveWire = 7
  case extensionPoint = 65
}

public enum OcaNetworkControlProtocol: OcaUint8, Codable, Sendable, CaseIterable {
  case none = 0
  case ocp01 = 1 // TCP/IP
  case ocp02 = 2 // USB
  case ocp03 = 3 // JSON
}

public enum Ocp1IPParametersType: OcaUint8, Codable, Sendable, CaseIterable {
  case unknown = 0
  case linkLocal = 1
  case dhcp = 2
  case `static` = 3
}

public struct Ocp1SystemInterfaceParameters: Codable, Sendable {
  public typealias EUI48 = OcaMacAddress.EUI48

  public let version: OcaUint16 // 1
  public let hostname: OcaString
  public let interfaceIndex: OcaUint32
  public let subnetMaskLength: OcaUint8
  public let defaultGateway: OcaString
  public let dnsServers: OcaString // comma-separated
  public let dnsDomainName: OcaString
  public let linkUp: OcaBoolean
  public let adapterSpeed: OcaUint64 // 1_000_000 for a 1Gbps link
  public let parametersType: Ocp1IPParametersType
  public let macAddress: EUI48
  public let linkType: OcaNetworkLinkType

  public init(
    version: OcaUint16,
    hostname: OcaString,
    interfaceIndex: OcaUint32,
    subnetMaskLength: OcaUint8,
    defaultGateway: OcaString,
    dnsServers: OcaString,
    dnsDomainName: OcaString,
    linkUp: OcaBoolean,
    adapterSpeed: OcaUint64,
    parametersType: Ocp1IPParametersType,
    macAddress: EUI48,
    linkType: OcaNetworkLinkType
  ) {
    self.version = version
    self.hostname = hostname
    self.interfaceIndex = interfaceIndex
    self.subnetMaskLength = subnetMaskLength
    self.defaultGateway = defaultGateway
    self.dnsServers = dnsServers
    self.dnsDomainName = dnsDomainName
    self.linkUp = linkUp
    self.adapterSpeed = adapterSpeed
    self.parametersType = parametersType
    self.macAddress = macAddress
    self.linkType = linkType
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    version = try container.decode(OcaUint16.self, forKey: .version)
    hostname = try container.decode(OcaString.self, forKey: .hostname)
    interfaceIndex = try container.decode(OcaUint32.self, forKey: .interfaceIndex)
    subnetMaskLength = try container.decode(OcaUint8.self, forKey: .subnetMaskLength)
    defaultGateway = try container.decode(OcaString.self, forKey: .defaultGateway)
    dnsServers = try container.decode(OcaString.self, forKey: .dnsServers)
    dnsDomainName = try container.decode(OcaString.self, forKey: .dnsDomainName)
    linkUp = try container.decode(OcaBoolean.self, forKey: .linkUp)
    adapterSpeed = try container.decode(OcaUint64.self, forKey: .adapterSpeed)
    parametersType = try container.decode(Ocp1IPParametersType.self, forKey: .parametersType)
    var macAddressContainer = try container.nestedUnkeyedContainer(forKey: .macAddress)
    var macAddress: EUI48 = (0, 0, 0, 0, 0, 0)
    macAddress.0 = try macAddressContainer.decode(OcaUint8.self)
    macAddress.1 = try macAddressContainer.decode(OcaUint8.self)
    macAddress.2 = try macAddressContainer.decode(OcaUint8.self)
    macAddress.3 = try macAddressContainer.decode(OcaUint8.self)
    macAddress.4 = try macAddressContainer.decode(OcaUint8.self)
    macAddress.5 = try macAddressContainer.decode(OcaUint8.self)
    self.macAddress = macAddress
    linkType = try container.decode(OcaNetworkLinkType.self, forKey: .linkType)
  }

  public enum CodingKeys: CodingKey {
    case version
    case hostname
    case interfaceIndex
    case subnetMaskLength
    case defaultGateway
    case dnsServers
    case dnsDomainName
    case linkUp
    case adapterSpeed
    case parametersType
    case macAddress
    case linkType
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(version, forKey: .version)
    try container.encode(hostname, forKey: .hostname)
    try container.encode(interfaceIndex, forKey: .interfaceIndex)
    try container.encode(subnetMaskLength, forKey: .subnetMaskLength)
    try container.encode(defaultGateway, forKey: .defaultGateway)
    try container.encode(dnsServers, forKey: .dnsServers)
    try container.encode(dnsDomainName, forKey: .dnsDomainName)
    try container.encode(linkUp, forKey: .linkUp)
    try container.encode(adapterSpeed, forKey: .adapterSpeed)
    try container.encode(parametersType, forKey: .parametersType)
    var macAddressContainer = container.nestedUnkeyedContainer(forKey: .macAddress)
    try macAddressContainer.encode(macAddress.0)
    try macAddressContainer.encode(macAddress.1)
    try macAddressContainer.encode(macAddress.2)
    try macAddressContainer.encode(macAddress.3)
    try macAddressContainer.encode(macAddress.4)
    try macAddressContainer.encode(macAddress.5)
    try container.encode(linkType, forKey: .linkType)
  }

  public var systemInterfaceParameters: OcaBlob {
    get throws {
      try OcaBlob(Ocp1Encoder().encode(self) as [UInt8])
    }
  }
}

public typealias OcaNetworkAddress = OcaBlob

/// Descriptor of a system interface used by a network (CM3, deprecated). Its format is data
/// network type dependent.
///
/// AES70-2-2023 defines this as a typedef of `OcaBlob`, so each one is marshaled as a single
/// blob. AES70-2-2018 defined it instead as a structure of two blobs, which SwiftOCA puts in
/// the blob: see `Ocp1NetworkSystemInterfaceDescriptor`.
public typealias OcaNetworkSystemInterfaceDescriptor = OcaBlob

/// What SwiftOCA puts in an `OcaNetworkSystemInterfaceDescriptor`: the AES70-2-2018 structure,
/// marshaled with OCP.1 rules. AES70-3-2018 clause 5.6.4 gives the content of its two blobs,
/// an `Ocp1SystemInterfaceParameters` and an `Ocp1NetworkAddress`.
///
/// ```swift
/// let descriptor = try Ocp1NetworkSystemInterfaceDescriptor(
///   systemInterfaceParameters: parameters,
///   myNetworkAddress: address
/// ).blob
/// let address = try descriptor.decode(Ocp1NetworkSystemInterfaceDescriptor.self).networkAddress
/// ```
public struct Ocp1NetworkSystemInterfaceDescriptor: Ocp1TypedBlobRepresentable, Sendable,
  Equatable, CustomStringConvertible
{
  public let systemInterfaceParameters: OcaBlob
  public let myNetworkAddress: OcaNetworkAddress

  public init(systemInterfaceParameters: OcaBlob, myNetworkAddress: OcaNetworkAddress) {
    self.systemInterfaceParameters = systemInterfaceParameters
    self.myNetworkAddress = myNetworkAddress
  }

  public init(
    systemInterfaceParameters: Ocp1SystemInterfaceParameters,
    myNetworkAddress: Ocp1NetworkAddress
  ) throws {
    try self.init(
      systemInterfaceParameters: systemInterfaceParameters.systemInterfaceParameters,
      myNetworkAddress: myNetworkAddress.networkAddress
    )
  }

  public var parameters: Ocp1SystemInterfaceParameters {
    get throws {
      try Ocp1Decoder().decode(
        Ocp1SystemInterfaceParameters.self,
        from: [UInt8](systemInterfaceParameters)
      )
    }
  }

  public var networkAddress: Ocp1NetworkAddress {
    get throws {
      try Ocp1NetworkAddress(networkAddress: myNetworkAddress)
    }
  }

  public var description: String {
    do {
      return try "\(type(of: self))(systemInterfaceParameters: \(parameters), myNetworkAddress: \(networkAddress))"
    } catch {
      return "\(type(of: self))(systemInterfaceParameters: \(systemInterfaceParameters), myNetworkAddress: \(myNetworkAddress))"
    }
  }
}

public struct Ocp1NetworkAddress: Codable, Sendable, Equatable {
  public let address: OcaString
  public let port: OcaUint16

  public init(address: OcaString, port: OcaUint16) {
    self.address = address
    self.port = port
  }

  public init(networkAddress: OcaNetworkAddress) throws {
    self = try Ocp1Decoder().decode(Ocp1NetworkAddress.self, from: [UInt8](networkAddress))
  }

  /// `networkAddress` points to a `sockaddr_in` or `sockaddr_in6` at any alignment; `length`,
  /// when given, is its size in bytes. Throws `unknownServiceType` for any other family and
  /// `invalidMessageSize` if `length` is shorter than the family's structure. A link-local
  /// address is presented without a scope embedded in it (KAME).
  public init(_ networkAddress: UnsafePointer<sockaddr>, length: socklen_t? = nil) throws {
    let inet: InetSocketAddress
    do {
      inet = try InetSocketAddress(UnsafeRawPointer(networkAddress), length: length.map { Int($0) })
    } catch .unsupportedFamily {
      throw Ocp1Error.unknownServiceType
    } catch .shortAddress {
      throw Ocp1Error.invalidMessageSize
    }

    switch inet {
    case let .inet(sin):
      try self.init(socketAddress: sin)
    case let .inet6(sin6):
      try self.init(socketAddress: sin6.withoutEmbeddedScope)
    }
  }

  private init(socketAddress: some SocketAddress) throws {
    address = try socketAddress.presentationAddressNoPort
    port = try socketAddress.port // already in host order
  }

  public var networkAddress: OcaNetworkAddress {
    get throws {
      try OcaBlob(Ocp1Encoder().encode(self) as [UInt8])
    }
  }
}

public typealias OcaAdaptationIdentifier = OcaString

// the model deprecates these
@_spi(SwiftOCAPrivate)
extension OcaNetworkLinkType: OcaDeprecated {}
@_spi(SwiftOCAPrivate)
extension OcaNetworkControlProtocol: OcaDeprecated {}
@_spi(SwiftOCAPrivate)
extension OcaNetworkMediaProtocol: OcaDeprecated {}
