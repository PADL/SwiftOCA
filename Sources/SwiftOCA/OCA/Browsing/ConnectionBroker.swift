//
// Copyright (c) 2025-2026 PADL Software Pty Ltd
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

#if canImport(Darwin) || canImport(dnssd) || os(Android)

import AsyncAlgorithms
import AsyncExtensions
import Dispatch
import Foundation
import Logging
import SocketAddress
#if os(Android)
// sa_family_t and AF_UNSPEC come from Bionic, which Foundation does not
// re-export on Android.
import Android
#endif

/// A client-side connection broker that discovers OCA devices via DNS Service Discovery
/// and manages connections to them.
///
/// The connection broker automatically discovers OCA devices on the network using DNS-SD,
/// maintains a registry of available devices, and provides connection management functionality.
/// It supports both TCP and UDP OCA connections and emits events for device lifecycle changes.
///
/// Example usage:
/// ```swift
/// let broker = await OcaConnectionBroker()
///
/// // Listen for device events
/// for await event in broker.events {
///   switch event.eventType {
///   case .deviceAdded:
///     print("Device added: \(event.deviceIdentifier.name)")
///   case .deviceRemoved:
///     print("Device removed: \(event.deviceIdentifier.name)")
///   case .connectionStateChanged(let state):
///     print("Connection state changed: \(state)")
///   }
/// }
///
/// // Connect to a discovered device
/// try await broker.connect(device: deviceIdentifier)
///
/// // Use the connection
/// try await broker.withConnectedDevice(deviceIdentifier) { connection in
///   // Perform operations with the connection
/// }
/// ```
public actor OcaConnectionBroker {
  /// Uniquely identifies an OCA device discovered via DNS Service Discovery.
  ///
  /// A device identifier combines the device's model GUID and serial number to provide
  /// a unique identifier that persists across network sessions. The identifier also
  /// maintains the DNS-SD query information for device resolution.
  public struct DeviceIdentifier: Sendable, Hashable, Identifiable, CustomStringConvertible {
    public typealias ID = String

    public let serialNumber: OcaString
    public let modelGUID: OcaModelGUID
    public let serviceType: OcaNetworkAdvertisingServiceType
    public var name: OcaString

    public static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.serviceType == rhs.serviceType
        && lhs.modelGUID == rhs.modelGUID
        && lhs.serialNumber == rhs.serialNumber
    }

    public func hash(into hasher: inout Hasher) {
      hasher.combine(serviceType)
      hasher.combine(modelGUID)
      hasher.combine(serialNumber)
    }

    public var id: ID { "\(serviceType)#\(modelGUID)#\(serialNumber)" }

    public var description: String { id }

    public init(
      serviceType: OcaNetworkAdvertisingServiceType,
      modelGUID: OcaModelGUID,
      serialNumber: OcaString,
      name: OcaString
    ) {
      self.serviceType = serviceType
      self.modelGUID = modelGUID
      self.serialNumber = serialNumber
      self.name = name
    }

    public init?(_ string: String) {
      let components = string.components(separatedBy: "#")
      guard components.count == 3 else { return nil }

      guard let serviceType = OcaNetworkAdvertisingServiceType(components[0]),
            let modelGUID = try? OcaModelGUID(components[1])
      else {
        return nil
      }

      self.init(
        serviceType: serviceType,
        modelGUID: modelGUID,
        serialNumber: components[2],
        name: ""
      )
    }
  }

  /// Represents the type of event emitted by the connection broker.
  public enum EventType: Equatable, Sendable {
    /// A new device has been discovered on the network
    case deviceAdded
    /// A device has been removed from the network or is no longer available
    case deviceRemoved
    /// An existing device has been updated (e.g. renamed via DNS-SD)
    case deviceUpdated
    /// The connection state of a device has changed
    case connectionStateChanged(OcaConnectionState)
  }

  /// An event emitted by the connection broker containing information about device lifecycle
  /// changes.
  ///
  /// Events are emitted when devices are discovered or removed from the network, and when
  /// connection states change for registered devices.
  public struct Event: Sendable {
    /// The type of event that occurred
    public let eventType: EventType
    /// The device identifier associated with this event
    public let deviceIdentifier: DeviceIdentifier
  }

  /// Makes the connection for a discovered device, for example to choose a transport
  /// backend other than the platform default. It is given the device's service info, its
  /// addresses in the broker's preference order, and the connection options with the
  /// service type's protocol applied. ``makeDefaultConnection(for:serviceInfo:addresses:options:)``
  /// is the default, and a factory can call it for the devices it doesn't handle.
  public typealias ConnectionFactory = @Sendable (
    _ device: DeviceIdentifier,
    _ serviceInfo: AnyOcaNetworkAdvertisingServiceInfo,
    _ addresses: [Data],
    _ options: OcaConnectionOptions
  ) async throws -> OcaConnection

  /// The platform's default connection for a device's service type: the TCP or UDP
  /// backend for the platform, or a WebSocket to the advertised path.
  public static func makeDefaultConnection(
    for device: DeviceIdentifier,
    serviceInfo: AnyOcaNetworkAdvertisingServiceInfo,
    addresses: [Data],
    options: OcaConnectionOptions
  ) async throws -> OcaConnection {
    switch device.serviceType.transport {
    case .tcp:
      return try await OcaTCPConnection(deviceAddresses: addresses, options: options)
    case .udp:
      return try await OcaUDPConnection(deviceAddresses: addresses, options: options)
    #if os(macOS) || os(iOS)
    case .tcpWebSocket:
      let path = ((try? serviceInfo.txtRecords["path"]) ?? nil).flatMap { $0.isEmpty ? nil : $0 }
        .map { $0.hasPrefix("/") ? $0 : "/" + $0 } ?? "/"
      let url = try URL(string: "ws://\(serviceInfo.hostname):\(serviceInfo.port)\(path)")!
      return await OcaFlyingFoxConnection(url: url, options: options)
    #endif
    default:
      throw Ocp1Error.unknownServiceType
    }
  }

  struct DeviceInfo: Sendable, Hashable {
    let deviceIdentifier: DeviceIdentifier
    let serviceInfo: AnyOcaNetworkAdvertisingServiceInfo

    init(deviceIdentifier: DeviceIdentifier, serviceInfo: any OcaNetworkAdvertisingServiceInfo) {
      self.deviceIdentifier = deviceIdentifier
      self.serviceInfo = AnyOcaNetworkAdvertisingServiceInfo(serviceInfo)
    }

    var serviceType: OcaNetworkAdvertisingServiceType {
      deviceIdentifier.serviceType
    }

    var host: String {
      get throws {
        try serviceInfo.hostname
      }
    }

    var port: UInt16 {
      get throws {
        try serviceInfo.port
      }
    }

    private static func addressToFamily(_ data: Data) -> sa_family_t {
      (try? AnySocketAddress(bytes: Array(data)).family) ?? sa_family_t(AF_UNSPEC)
    }

    var addresses: [Data] {
      get throws {
        try serviceInfo.addresses.sorted { lhs, rhs in
          let lhsFamily = Self.addressToFamily(lhs), rhsFamily = Self.addressToFamily(rhs)
          // IPv4 before IPv6 (preference order), then a total order within a
          // family so the same address set always sorts identically — resolver
          // reordering is then not mistaken for a change (no reconnect churn),
          // while a genuine add/remove still is.
          if lhsFamily != rhsFamily { return lhsFamily < rhsFamily }
          return Array(lhs).lexicographicallyPrecedes(Array(rhs))
        }
      }
    }

    var firstAddress: Data {
      get throws {
        guard let address = try addresses.first else {
          throw Ocp1Error.serviceResolutionFailed
        }
        return address
      }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.deviceIdentifier == rhs.deviceIdentifier && lhs.serviceInfo == rhs.serviceInfo
    }

    func hash(into hasher: inout Hasher) {
      deviceIdentifier.hash(into: &hasher)
      serviceInfo.hash(into: &hasher)
    }

    /// The WebSocket path from the `path` TXT record (AES70-4 Table 5), `/` by default.
    func openConnection(
      options: OcaConnectionOptions,
      factory: ConnectionFactory
    ) async throws -> OcaConnection {
      // the service type decides the protocol; the caller's options decide the rest
      try await factory(
        deviceIdentifier,
        serviceInfo,
        addresses,
        options.copy(controlProtocol: serviceType.controlProtocol)
      )
    }
  }

  private final class DeviceConnection: @unchecked Sendable {
    let connection: OcaConnection
    var connectionStateMonitor: Task<(), Error>?

    init(
      deviceIdentifier: DeviceIdentifier,
      connection: OcaConnection,
      broker: OcaConnectionBroker
    ) {
      self.connection = connection
      connectionStateMonitor = Task { @OcaConnectionActor [weak broker] in
        for try await connectionState in connection.connectionState {
          let event = Event(
            eventType: .connectionStateChanged(connectionState),
            deviceIdentifier: deviceIdentifier
          )
          broker?._eventsContinuation.yield(event)
        }
      }
    }

    func expire() async {
      connectionStateMonitor?.cancel()
      connectionStateMonitor = nil
      try? await connection.disconnect()
    }

    deinit {
      connectionStateMonitor?.cancel()
    }
  }

  private final class BrowserMonitor {
    let browser: OcaNetworkAdvertisingServiceBrowser
    var browserMonitor: Task<(), Error>?

    init(serviceType: OcaNetworkAdvertisingServiceType, broker: OcaConnectionBroker) throws {
      #if canImport(Darwin)
      browser = try OcaNetServiceBrowser(serviceType: serviceType)
      #elseif canImport(dnssd)
      browser = try OcaDNSServiceBrowser(serviceType: serviceType)
      #elseif os(Android)
      browser = try OcaNsdServiceBrowser(serviceType: serviceType)
      #else
      throw Ocp1Error.serviceBrowsingUnavailable
      #endif
      let options = broker._connectionOptions
      browserMonitor = Task { @Sendable [weak broker, browser] in
        do {
          try await browser.start()
        } catch {
          broker?._logger.warning("cannot browse for \(serviceType.rawValue): \(error)")
          throw error
        }
        await OcaConnectionBroker._forEachBrowseResult(in: browser.browseResults) { [weak broker] in
          // resolved before the broker is asked, so that a service slow to answer does not
          // keep the broker alive
          if case let .added(serviceInfo) = $0 {
            guard await OcaConnectionBroker._resolve(serviceInfo, options: options) else { return }
          }
          try? await broker?._onBrowseResult($0)
        }
      }
    }

    deinit {
      browserMonitor?.cancel()
      try? browser.stop()
    }
  }

  private static let _defaultServiceTypes = Set([
    OcaNetworkAdvertisingServiceType.tcp,
    OcaNetworkAdvertisingServiceType.udp,
    OcaNetworkAdvertisingServiceType.tcpWebSocket,
    OcaNetworkAdvertisingServiceType.tcpJson,
    OcaNetworkAdvertisingServiceType.udpJson,
    OcaNetworkAdvertisingServiceType.tcpWebSocketJson,
  ])

  /// An async sequence of events emitted by the connection broker.
  ///
  /// This sequence provides notifications about device lifecycle changes and connection state
  /// updates.
  /// Events are emitted when devices are discovered or removed from the network, and when
  /// connection
  /// states change for registered devices.
  ///
  /// - Returns: An async sequence of `Event` instances
  public let events: AsyncStream<Event>

  private let _logger: Logger
  private let _serviceTypes: Set<OcaNetworkAdvertisingServiceType>
  private var _browsers = [OcaNetworkAdvertisingServiceType: BrowserMonitor]()
  private var _devices = [DeviceIdentifier: DeviceInfo]()
  private var _connections = [DeviceIdentifier: DeviceConnection]()
  private var _pendingOpens = [DeviceIdentifier: Task<OcaConnection, Error>]()
  private var _deviceExpiryTasks = [DeviceIdentifier: Task<Void, Error>]()
  private let _connectionOptions: OcaConnectionOptions
  private let _connectionFactory: ConnectionFactory
  private let _deviceExpiryTimeout: Duration
  private let _eventsContinuation: AsyncStream<Event>.Continuation
  private let _deviceModels: [OcaModelGUID]?

  private func _getRegisteredConnection(for device: DeviceIdentifier) throws -> DeviceConnection {
    guard let connection = _connections[device] else {
      throw Ocp1Error.notConnected
    }
    return connection
  }

  private func _getDeviceInfo(for device: DeviceIdentifier) throws -> DeviceInfo {
    guard let deviceInfo = _devices[device] else {
      throw Ocp1Error.endpointNotRegistered
    }
    return deviceInfo
  }

  private func _removeConnection(for device: DeviceIdentifier) -> DeviceConnection? {
    if let index = _connections.index(forKey: device) {
      let connection = _connections.values[index]
      _connections.remove(at: index)
      return connection
    } else {
      return nil
    }
  }

  private func _onBrowserDeviceAdded(
    _ serviceInfo: any OcaNetworkAdvertisingServiceInfo
  ) async throws {
    let deviceIdentifier = try DeviceIdentifier(serviceInfo: serviceInfo)

    // Filter by device model if specified
    if let deviceModels = _deviceModels,
       !deviceModels.contains(deviceIdentifier.modelGUID)
    {
      return
    }

    let device = DeviceInfo(deviceIdentifier: deviceIdentifier, serviceInfo: serviceInfo)
    let isExistingDevice =
      _devices[deviceIdentifier] != nil || _connections[deviceIdentifier] != nil
    _devices[deviceIdentifier] = device

    // Keep a live connection's candidate addresses current; the setter ignores
    // an unchanged set and migrates only when the address in use disappears.
    try? withDeviceConnection(deviceIdentifier) { existingConnection in
      if let mutableConnection = existingConnection as? OcaMutableSocketAddressConnection {
        mutableConnection.deviceAddressData = try device.addresses
      }
    }

    let eventType: EventType = isExistingDevice ? .deviceUpdated : .deviceAdded
    let event = Event(eventType: eventType, deviceIdentifier: deviceIdentifier)
    _eventsContinuation.yield(event)
  }

  private func _removeDevice(with deviceIdentifier: DeviceIdentifier) {
    _devices[deviceIdentifier] = nil
  }

  private func _onBrowserDeviceRemoved(
    _ serviceInfo: any OcaNetworkAdvertisingServiceInfo
  ) async throws {
    // note: we can't initialize a DeviceIdentifier() from the serviceInfo because a removed service
    // cannot be resolved
    guard let deviceIdentifier = _devices.values.first(where: {
      $0.serviceInfo == AnyOcaNetworkAdvertisingServiceInfo(serviceInfo)
    })?.deviceIdentifier else {
      throw Ocp1Error.serviceResolutionFailed
    }

    _removeDevice(with: deviceIdentifier)
    _scheduleDeviceExpiry(for: deviceIdentifier)
  }

  /// A browse removal is a hint, not a fact: a device re-registering under
  /// another DNS-SD instance name sends a goodbye for the old one first.
  private func _scheduleDeviceExpiry(for deviceIdentifier: DeviceIdentifier) {
    guard _deviceExpiryTasks[deviceIdentifier] == nil else { return }
    let timeout = _deviceExpiryTimeout
    _deviceExpiryTasks[deviceIdentifier] = Task { [weak self] in
      repeat {
        try await Task.sleep(for: timeout)
      } while await self?._expireDeviceIfAbsent(deviceIdentifier) == false
    }
  }

  /// Returns false while the device is unadvertised but its connection is still
  /// alive; the expiry task then checks again after another timeout.
  private func _expireDeviceIfAbsent(_ deviceIdentifier: DeviceIdentifier) async -> Bool {
    if _devices[deviceIdentifier] == nil, let connection = _connections[deviceIdentifier] {
      if await connection.connection.isConnected { return false }
    }

    // re-check between suspensions: a concurrent add may have re-registered the
    // device, and its .deviceAdded/.deviceUpdated must not be contradicted
    if _devices[deviceIdentifier] == nil {
      _cancelPendingOpen(for: deviceIdentifier)
      let expiringConnection = _removeConnection(for: deviceIdentifier)
      await expiringConnection?.expire()
    }

    _deviceExpiryTasks[deviceIdentifier] = nil
    if _devices[deviceIdentifier] == nil {
      _eventsContinuation.yield(Event(eventType: .deviceRemoved, deviceIdentifier: deviceIdentifier))
    }
    return true
  }

  /// Resolves a service, trying again for as long as it is advertised: it is only reported
  /// once, so one given up on would not be seen until browsing was restarted. It waits
  /// between tries as a connection does to reconnect, but without a limit to them. Returns
  /// false if cancelled first.
  static func _resolve(
    _ serviceInfo: any OcaNetworkAdvertisingServiceInfo,
    options: OcaConnectionOptions
  ) async -> Bool {
    var backoff = options.reconnectPauseInterval
    var tries = 0
    while !Task.isCancelled {
      if (try? await serviceInfo.resolve()) != nil { return !Task.isCancelled }
      if options.reconnectExponentialBackoffThreshold.contains(tries) { backoff *= 2 }
      tries += 1
      try? await Task.sleep(for: backoff)
    }
    return false
  }

  /// Hands each browse result to `body` in a task of its own, so that a service slow to
  /// resolve does not hold up the others. The results for one service keep their order, each
  /// cancelling the task of the last, which it supersedes. When there are no more results
  /// nothing can say that a service has gone, so any tasks left are cancelled.
  static func _forEachBrowseResult(
    in results: AsyncStream<OcaNetworkAdvertisingServiceBrowserResult>,
    _ body: @escaping @Sendable (OcaNetworkAdvertisingServiceBrowserResult) async -> ()
  ) async {
    var last = [String: Task<(), Never>]()
    for await result in results {
      let id = result.info.id
      let previous = last[id]
      previous?.cancel()
      last[id] = Task {
        await previous?.value
        await body(result)
      }
    }
    last.values.forEach { $0.cancel() }
  }

  func _onBrowseResult(_ result: OcaNetworkAdvertisingServiceBrowserResult) async throws {
    switch result {
    case let .added(serviceInfo):
      try await _onBrowserDeviceAdded(serviceInfo)
    case let .removed(serviceInfo):
      try await _onBrowserDeviceRemoved(serviceInfo)
    }
  }

  /// Initializes a new connection broker with the specified connection options.
  ///
  /// The broker immediately starts discovering OCA devices on the network via DNS Service Discovery
  /// for both TCP and UDP service types. Device discovery runs continuously in the background.
  ///
  /// A service type that cannot be browsed for, as when the DNS-SD responder is not
  /// running, is logged to `logger` and left out; `refreshBrowsing()` tries it again.
  ///
  /// - Parameter connectionOptions: Configuration options for connections created by this broker.
  ///   Defaults to standard options if not specified.
  /// - Parameter connectionFactory: Makes each device's connection. Defaults to
  ///   ``makeDefaultConnection(for:serviceInfo:addresses:options:)``.
  public init(
    connectionOptions: OcaConnectionOptions = .init(),
    serviceTypes: Set<OcaNetworkAdvertisingServiceType>? = nil,
    deviceModels: [OcaModelGUID]? = nil,
    deviceExpiryTimeout: Duration = .seconds(10),
    connectionFactory: @escaping ConnectionFactory = { device, serviceInfo, addresses, options in
      try await makeDefaultConnection(
        for: device,
        serviceInfo: serviceInfo,
        addresses: addresses,
        options: options
      )
    },
    logger: Logger = Logger(label: "com.padl.SwiftOCA")
  ) async {
    _logger = logger
    _connectionOptions = connectionOptions
    _connectionFactory = connectionFactory
    _deviceModels = deviceModels
    _deviceExpiryTimeout = deviceExpiryTimeout

    // Create AsyncStream for events
    let (stream, continuation) = AsyncStream<Event>.makeStream()
    events = stream
    _eventsContinuation = continuation

    _serviceTypes = serviceTypes ?? Self._defaultServiceTypes
    refreshBrowsing()
  }

  deinit {
    _eventsContinuation.finish()
  }

  private func _registerConnection(_ connection: OcaConnection, for device: DeviceIdentifier) {
    _connections[device] = DeviceConnection(
      deviceIdentifier: device,
      connection: connection,
      broker: self
    )
  }

  private func _connect(_ connection: OcaConnection) async throws {
    do {
      try await connection.connect()
    } catch Ocp1Error.alreadyConnected {
    } catch Ocp1Error.connectionAlreadyInProgress {}
  }

  private func _cancelPendingOpen(for device: DeviceIdentifier) {
    _pendingOpens.removeValue(forKey: device)?.cancel()
  }

  func _open(
    device: DeviceIdentifier,
    connect: Bool = false
  ) async throws {
    if let connection = try? _getRegisteredConnection(for: device) {
      if connect { try await _connect(connection.connection) }
      return
    }

    // the actor can be re-entered whilst suspended in openConnection()/connect()
    // below; concurrent callers must await the in-flight open rather than create
    // (and connect) a second OcaConnection for the same device
    if let pending = _pendingOpens[device] {
      let connection = try await pending.value
      if connect { try await _connect(connection) }
      return
    }

    let deviceInfo = try _getDeviceInfo(for: device)
    let pending = Task { () -> OcaConnection in
      let connection = try await deviceInfo.openConnection(
        options: _connectionOptions,
        factory: _connectionFactory
      )
      if connect { try await connection.connect() }
      do {
        // the device may have been deregistered whilst we were suspended
        try Task.checkCancellation()
      } catch {
        try? await connection.disconnect()
        throw error
      }
      _registerConnection(connection, for: device)
      return connection
    }
    _pendingOpens[device] = pending
    defer {
      if _pendingOpens[device] == pending {
        _pendingOpens[device] = nil
      }
    }
    _ = try await pending.value
  }

  /// Registers a device with an already-established connection, bypassing DNS-SD discovery.
  ///
  /// This is useful for testing or when the device address is known ahead of time.
  /// After registration, the device is treated as if it were discovered via DNS-SD.
  ///
  /// - Parameters:
  ///   - device: The device identifier to register
  ///   - connection: The connection to use for this device
  public func register(
    device: DeviceIdentifier,
    connection: OcaConnection
  ) {
    _cancelPendingOpen(for: device)
    _registerConnection(connection, for: device)
    let event = Event(eventType: .deviceAdded, deviceIdentifier: device)
    _eventsContinuation.yield(event)
  }

  /// Deregisters a previously registered device, disconnecting and removing its connection.
  ///
  /// Emits a `.deviceRemoved` event. This is the counterpart to ``register(device:connection:)``.
  ///
  /// - Parameter device: The device identifier to deregister
  public func deregister(device: DeviceIdentifier) async {
    _cancelPendingOpen(for: device)
    let connection = _removeConnection(for: device)
    await connection?.expire()
    let event = Event(eventType: .deviceRemoved, deviceIdentifier: device)
    _eventsContinuation.yield(event)
  }

  public func open(device: DeviceIdentifier) async throws {
    try await _open(device: device, connect: false)
  }

  /// Establishes a connection to the specified device.
  ///
  /// This method creates a connection to the device if one doesn't exist, and then attempts to
  /// connect.
  /// If a connection already exists and is connected, this method has no effect. If the connection
  /// exists
  /// but is not connected, it will attempt to reconnect.
  ///
  /// The connection type (TCP or UDP) is determined by the device's advertised service type
  /// discovered
  /// via DNS-SD. Multiple network addresses may be attempted if the device resolves to multiple
  /// addresses.
  ///
  /// - Parameter device: The device identifier for the device to connect to
  /// - Throws: `Ocp1Error.endpointNotRegistered` if the device hasn't been discovered
  /// - Throws: `Ocp1Error.remoteDeviceResolutionFailed` if the device's network address cannot be
  /// resolved
  /// - Throws: Connection-specific errors if the connection attempt fails
  public func connect(device: DeviceIdentifier) async throws {
    try await _open(device: device, connect: true)
  }

  /// Disconnects from the specified device.
  ///
  /// This method gracefully disconnects from the device and optionally removes it from the device
  /// registry.
  /// The connection object remains registered unless `retiring` is true, allowing for reconnection
  /// later.
  ///
  /// - Parameter device: The device identifier for the device to disconnect from
  /// - Parameter retiring: If true, removes the device from the registry after disconnecting.
  ///   Defaults to false.
  /// - Throws: `Ocp1Error.notConnected` if no connection exists for the device
  /// - Throws: Connection-specific errors during disconnection
  public func disconnect(device: DeviceIdentifier, retiring: Bool = false) async throws {
    try await withDeviceConnection(device) { connection in
      try await connection.disconnect()
    }
    if retiring {
      _devices.removeValue(forKey: device)
    }
  }

  /// Executes a closure with a connected device, ensuring the connection is available.
  ///
  /// This method provides safe access to a device connection by ensuring the device is connected
  /// before executing the provided closure. The connection is guaranteed to be available within
  /// the closure's execution context.
  ///
  /// Example usage:
  /// ```swift
  /// let deviceName = try await broker.withConnectedDevice(deviceId) { connection in
  ///   let root = try await connection.rootBlock
  ///   return try await root.getDeviceName()
  /// }
  /// ```
  ///
  /// - Parameter device: The device identifier for the device to access
  /// - Parameter body: A closure that receives the connection and returns a value of type T
  /// - Returns: The value returned by the closure
  /// - Throws: `Ocp1Error.notConnected` if no connection exists or the device is not connected
  /// - Throws: Any error thrown by the closure
  public func withDeviceConnection<T>(
    _ device: DeviceIdentifier,
    body: (_ connection: OcaConnection) async throws -> T
  ) async throws -> T {
    let connection = try _getRegisteredConnection(for: device)
    return try await body(connection.connection)
  }

  public func withDeviceConnection<T>(
    _ device: DeviceIdentifier,
    body: (_ connection: OcaConnection) throws -> T
  ) throws -> T {
    let connection = try _getRegisteredConnection(for: device)
    return try body(connection.connection)
  }

  public var registeredDevices: [DeviceIdentifier] {
    Array(_devices.keys)
  }

  /// Returns the resolved DNS-SD service info for a discovered device.
  ///
  /// This lets a caller that uses the broker only for browsing connect to the device itself,
  /// using the advertised hostname, port, addresses, service type and TXT records (such as
  /// `path` for WebSocket services). The service info is resolved before `.deviceAdded` or
  /// `.deviceUpdated` is emitted, so no connection or further resolution is needed.
  ///
  /// The service info is available after a `.deviceAdded` or `.deviceUpdated` event, until
  /// the device stops being advertised. A DNS-SD removal makes it unavailable at once, before
  /// the `.deviceRemoved` event that follows the expiry timeout. Devices registered with
  /// ``register(device:connection:)`` have no service info.
  ///
  /// - Parameter device: The device identifier for the discovered device
  /// - Returns: The device's resolved service info
  /// - Throws: `Ocp1Error.endpointNotRegistered` if the device isn't currently discovered
  public func serviceInfo(for device: DeviceIdentifier) throws
    -> AnyOcaNetworkAdvertisingServiceInfo
  {
    try _getDeviceInfo(for: device).serviceInfo
  }

  /// Returns the resolved addresses of a discovered device, in the order the broker tries them.
  ///
  /// IPv4 addresses come before IPv6 addresses, and addresses within a family have a stable
  /// order, so the same address set always gives the same array. Each element is a raw
  /// `sockaddr` structure. Availability is the same as for ``serviceInfo(for:)``.
  ///
  /// - Parameter device: The device identifier for the discovered device
  /// - Returns: The device's addresses, in preference order
  /// - Throws: `Ocp1Error.endpointNotRegistered` if the device isn't currently discovered
  /// - Throws: Service-specific errors if the addresses can't be read
  public func deviceAddresses(for device: DeviceIdentifier) throws -> [Data] {
    try _getDeviceInfo(for: device).addresses
  }

  @_spi(SwiftOCAPrivate)
  public func reenumerateRegisteredDevices() {
    for deviceIdentifier in registeredDevices {
      let event = Event(eventType: .deviceAdded, deviceIdentifier: deviceIdentifier)
      _eventsContinuation.yield(event)
    }
  }

  /// Restarts the DNS-SD browsers, forcing a fresh re-discovery of currently
  /// advertised services.
  ///
  /// Useful when there is evidence the broker's view is stale — for example
  /// after a device firmware update, when a device has been re-advertised
  /// under the same instance name with a changed address.
  /// `NetServiceBrowser` does not fire `didFind` callbacks when an existing
  /// service's A record changes; a refresh causes a fresh browser to scan
  /// `mDNSResponder`'s current state, which picks up address changes via
  /// the existing `_onBrowserDeviceAdded` path.
  ///
  /// Stale `_devices` entries for services that are no longer advertised
  /// are not cleared by this call; they linger until the underlying DNS-SD
  /// browser sees them go away or the caller deregisters them explicitly.
  ///
  /// A service type whose browser cannot start keeps the browser it had, if any.
  public func refreshBrowsing() {
    for serviceType in _serviceTypes {
      do {
        _browsers[serviceType] = try BrowserMonitor(serviceType: serviceType, broker: self)
      } catch {
        _logger.warning("cannot browse for \(serviceType.rawValue): \(error)")
      }
    }
  }

  /// Rebuilds the broker's view of the network from scratch: forgets every discovered
  /// device and restarts the DNS-SD browsers.
  ///
  /// Devices still advertised are rediscovered by the fresh browsers, keeping any live
  /// connection, and are reported as `.deviceUpdated` (or `.deviceAdded` if they had no
  /// connection). A device that is not rediscovered expires as if its advertisement had
  /// been withdrawn: `.deviceRemoved` follows after the expiry timeout, once its connection
  /// is no longer alive. Registered connections without service info are untouched.
  public func resetBrowsing() {
    let discovered = Array(_devices.keys)
    _devices.removeAll()
    for deviceIdentifier in discovered {
      _scheduleDeviceExpiry(for: deviceIdentifier)
    }
    refreshBrowsing()
  }
}

extension OcaConnectionBroker.DeviceIdentifier {
  /// From the TXT record of a service that has been resolved.
  init(serviceInfo: any OcaNetworkAdvertisingServiceInfo) throws {
    let txtRecord = try serviceInfo.txtRecords

    guard let modelGUID = txtRecord["modelGUID"],
          let serialNumber = txtRecord["serialNumber"]
    else {
      throw Ocp1Error.serviceResolutionFailed
    }

    try self.init(
      serviceType: serviceInfo.serviceType,
      modelGUID: OcaModelGUID(modelGUID),
      serialNumber: OcaString(serialNumber),
      name: serviceInfo.name
    )
  }
}

#endif
