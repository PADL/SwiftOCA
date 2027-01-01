//
// Copyright (c) 2024-2027 PADL Software Pty Ltd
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

public struct OcaPortClockMapEntry: Codable, Sendable, Equatable {
  public let clockONo: OcaONo
  public let srcType: OcaSamplingRateConverterType

  public init(clockONo: OcaONo, srcType: OcaSamplingRateConverterType) {
    self.clockONo = clockONo
    self.srcType = srcType
  }
}

public struct OcaSetPortClockMapEntryParameters: OcaParametersReflectable {
  public let portID: OcaPortID
  public let entry: OcaPortClockMapEntry

  public init(portID: OcaPortID, entry: OcaPortClockMapEntry) {
    self.portID = portID
    self.entry = entry
  }
}

public enum OcaNetworkAdvertisingService: OcaUint8, Codable, Sendable, CaseIterable {
  case dnsSD = 0
  case mDNS_DNSSD = 1
  case nmos = 2
  case expansionBase = 128
}

public enum OcaNetworkAdvertisingServiceType: String, Sendable, CaseIterable {
  case none = ""
  // OCP.1 (AES70-3)
  case tcp = "_oca._tcp."
  case tcpSecure = "_ocasec._tcp."
  case udp = "_oca._udp."
  case udpSecure = "_ocasec._udp."
  case tcpWebSocket = "_ocaws._tcp."
  /// OCP.1 over Noise, as AES70 Explorer 2 browses for it; not part of AES70
  case tcpNoise = "_ocanoise._tcp."
  // OCP.2 (AES70-4 Table 4)
  case tcpJson = "_ocajson._tcp."
  case tcpSecureJson = "_ocajsonsec._tcp."
  case udpJson = "_ocajson._udp."
  case tcpWebSocketJson = "_ocajsonws._tcp."

  public var shortDescription: String {
    switch self {
    case .none:
      ""
    case .tcp:
      "TCP"
    case .tcpSecure:
      "TLS"
    case .udp:
      "UDP"
    case .udpSecure:
      "DTLS"
    case .tcpWebSocket:
      "WS"
    case .tcpNoise:
      "Noise"
    case .tcpJson:
      "TCP/JSON"
    case .tcpSecureJson:
      "TLS/JSON"
    case .udpJson:
      "UDP/JSON"
    case .tcpWebSocketJson:
      "WS/JSON"
    }
  }

  /// The control protocol the service speaks.
  public var controlProtocol: OcaControlProtocol {
    switch self {
    case .none, .tcp, .tcpSecure, .udp, .udpSecure, .tcpWebSocket, .tcpNoise:
      .ocp1
    case .tcpJson, .tcpSecureJson, .udpJson, .tcpWebSocketJson:
      #if NonEmbeddedBuild
      .ocp2
      #else
      .ocp1
      #endif
    }
  }

  /// The OCP.1 service type for the same transport.
  public var transport: OcaNetworkAdvertisingServiceType {
    switch self {
    case .tcpJson: .tcp
    case .tcpSecureJson: .tcpSecure
    case .udpJson: .udp
    case .tcpWebSocketJson: .tcpWebSocket
    default: self
    }
  }

  /// The service type for this transport and `controlProtocol`.
  public func withControlProtocol(_ controlProtocol: OcaControlProtocol) -> Self {
    switch (transport, controlProtocol) {
    case (_, .ocp1):
      return transport
    #if NonEmbeddedBuild
    case (.tcp, .ocp2): return .tcpJson
    case (.tcpSecure, .ocp2): return .tcpSecureJson
    case (.udp, .ocp2): return .udpJson
    case (.tcpWebSocket, .ocp2): return .tcpWebSocketJson
    case (_, .ocp2): return transport
    #endif
    }
  }

  init?(_ string: String) {
    for aCase in Self.allCases {
      if string == String(describing: aCase) {
        self = aCase
        return
      }
    }

    return nil
  }
}

public struct OcaNetworkAdvertisingMechanism: Codable, Sendable, Equatable {
  public let service: OcaNetworkAdvertisingService
  /// JSON-encoded parameters, e.g.
  /// ServerAddresses: [`1.2.3.4`]
  /// RegistrationDomain: `.local`
  /// ServiceType: `_oca._tcp`
  /// ServiceName: `hostname`
  public let parameters: OcaParameterRecord

  public init(
    service: OcaNetworkAdvertisingService,
    parameters: OcaParameterRecord,
    networkInterfaceAssignment: OcaNetworkInterfaceAssignment
  ) {
    self.service = service
    self.parameters = parameters
  }
}

public struct OcaNetworkInterfaceAssignment: Codable, Sendable, Equatable {
  /// internal ID
  public let id: OcaID16
  /// ONo of network interface
  public let networkInterfaceONo: OcaONo
  /// assignment-specific, e.g. IP port as encoded UInt16
  public let networkBindingParameters: OcaBlob
  /// zero or more PSK identifies that apply to the IP port
  public let securityKeyIdentities: [OcaString]
  /// list of advertising mechanisms
  public let advertisingMechanisms: [OcaNetworkAdvertisingMechanism]

  public init(
    id: OcaID16,
    networkInterfaceONo: OcaONo,
    networkBindingParameters: OcaBlob,
    securityKeyIdentities: [OcaString],
    advertisingMechanisms: [OcaNetworkAdvertisingMechanism]
  ) {
    self.id = id
    self.networkInterfaceONo = networkInterfaceONo
    self.networkBindingParameters = networkBindingParameters
    self.securityKeyIdentities = securityKeyIdentities
    self.advertisingMechanisms = advertisingMechanisms
  }
}

public enum OcaNetworkInterfaceCommand: OcaUint8, Codable, Sendable, CaseIterable {
  case start = 0
  case stop = 1
  case restart = 2
}

public enum OcaNetworkInterfaceState: OcaUint8, Codable, Sendable, CaseIterable {
  case notReady = 0
  case ready = 1
  case fault = 2
}

public struct OcaNetworkInterfaceStatus: Codable, Sendable, Equatable {
  public let state: OcaNetworkInterfaceState
  public let adaptationData: OcaAdaptationData

  public init(state: OcaNetworkInterfaceState, adaptationData: OcaAdaptationData) {
    self.state = state
    self.adaptationData = adaptationData
  }
}

public typealias OcaIP4Address = OcaString
public typealias OcaIP4AddressAndPrefix = OcaString

public struct OcaIP4Gateway: Codable, Sendable, Equatable {
  public let destinationPrefix: OcaIP4AddressAndPrefix
  public let gatewayAddress: OcaIP4Address
  public let metric: OcaUint16

  public init(
    destinationPrefix: OcaIP4AddressAndPrefix,
    gatewayAddress: OcaIP4Address,
    metric: OcaUint16
  ) {
    self.destinationPrefix = destinationPrefix
    self.gatewayAddress = gatewayAddress
    self.metric = metric
  }
}

public enum OcaIP4AutoconfigMode: OcaUint8, Codable, Sendable, CaseIterable {
  case none = 0
  case dhcp = 1
  case dhcpLinkLocal = 2
  case linkLocal = 3
}

public struct OcaIP4NetworkSettings: Ocp1TypedBlobRepresentable, Sendable, Equatable {
  public let addressAndPrefix: OcaIP4AddressAndPrefix
  public let autoconfigMode: OcaIP4AutoconfigMode
  public let dhcpServerAddress: OcaIP4Address
  public let defaultGatewayAddress: OcaIP4Address
  public let additionalGateways: [OcaIP4Gateway]
  public let dnsServerAddresses: [OcaIP4Address]
  public let additionalParameters: OcaParameterRecord

  public init(
    addressAndPrefix: OcaIP4AddressAndPrefix,
    autoconfigMode: OcaIP4AutoconfigMode,
    dhcpServerAddress: OcaIP4Address,
    defaultGatewayAddress: OcaIP4Address,
    additionalGateways: [OcaIP4Gateway],
    dnsServerAddresses: [OcaIP4Address],
    additionalParameters: OcaParameterRecord
  ) {
    self.addressAndPrefix = addressAndPrefix
    self.autoconfigMode = autoconfigMode
    self.dhcpServerAddress = dhcpServerAddress
    self.defaultGatewayAddress = defaultGatewayAddress
    self.additionalGateways = additionalGateways
    self.dnsServerAddresses = dnsServerAddresses
    self.additionalParameters = additionalParameters
  }
}

public typealias OcaIP6Address = OcaString
public typealias OcaIP6AddressAndPrefix = OcaString

public struct OcaIP6Gateway: Codable, Sendable, Equatable {
  public let destinationPrefix: OcaIP6AddressAndPrefix
  public let gatewayAddress: OcaIP6Address
  public let metric: OcaUint16

  public init(
    destinationPrefix: OcaIP4AddressAndPrefix,
    gatewayAddress: OcaIP4Address,
    metric: OcaUint16
  ) {
    self.destinationPrefix = destinationPrefix
    self.gatewayAddress = gatewayAddress
    self.metric = metric
  }
}

public enum OcaIP6AutoconfigMode: OcaUint8, Codable, Sendable, CaseIterable {
  case none = 0
  case slaac = 1
  case dhcpStateless = 2
  case dhcpStateful = 3
}

public struct OcaIP6NetworkSettings: Ocp1TypedBlobRepresentable, Sendable, Equatable {
  public let addressAndPrefix: OcaIP6AddressAndPrefix
  public let autoconfigMode: OcaIP6AutoconfigMode
  public let linkLocalAddress: OcaIP6Address
  public let dhcpServerAddress: OcaIP6Address
  public let defaultGatewayAddress: OcaIP6Address
  public let additionalGateways: [OcaIP6Gateway]
  public let dnsServerAddresses: [OcaIP6Address]
  public let additionalParameters: OcaParameterRecord

  public init(
    addressAndPrefix: OcaIP6AddressAndPrefix,
    autoconfigMode: OcaIP6AutoconfigMode,
    linkLocalAddress: OcaIP6Address,
    dhcpServerAddress: OcaIP6Address,
    defaultGatewayAddress: OcaIP6Address,
    additionalGateways: [OcaIP6Gateway],
    dnsServerAddresses: [OcaIP6Address],
    additionalParameters: OcaParameterRecord
  ) {
    self.addressAndPrefix = addressAndPrefix
    self.autoconfigMode = autoconfigMode
    self.linkLocalAddress = linkLocalAddress
    self.dhcpServerAddress = dhcpServerAddress
    self.defaultGatewayAddress = defaultGatewayAddress
    self.additionalGateways = additionalGateways
    self.dnsServerAddresses = dnsServerAddresses
    self.additionalParameters = additionalParameters
  }
}
