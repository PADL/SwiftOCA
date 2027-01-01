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

#if canImport(COpenSSL) && canImport(IORing)

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Glibc
import IORing
internal import IORingUtils
import SocketAddress
@_spi(SwiftOCAPrivate)
import SwiftOCA
import Synchronization
import struct SystemPackage.Errno

/// An OCP.1 TCP connection secured by TLS or Noise. The socket is owned here; the engine sees
/// only the bytes pumped through it.
public class Ocp1SecureStreamConnection: OcaConnection, OcaMutableSocketAddressConnection {
  private let _ring: IORing
  package let _deviceAddressState: Mutex<OcaDeviceAddressState>
  private let _socket: Mutex<Socket?> = .init(nil)
  private let _engine: any Ocp1SecureStreamEngine

  override public var isDatagram: Bool { false }
  override public var hasTransportLayerSecurity: Bool { true }

  init(
    addressState: OcaDeviceAddressState,
    engine: any Ocp1SecureStreamEngine,
    options: OcaConnectionOptions,
    ring: IORing
  ) {
    _deviceAddressState = Mutex(addressState)
    _engine = engine
    _ring = ring
    super.init(options: options)
  }

  override public var localAddress: Data? {
    guard let socket = _socket.withLock({ $0 }) else { return nil }
    return try? AnySocketAddress(socket.localAddress).data
  }

  override public func connectDevice() async throws {
    try await _connectFirstReachableDeviceAddress()
    try await super.connectDevice()
  }

  package func _connectDevice(to deviceAddress: AnySocketAddress) async throws {
    // The engine carries its state across attempts; reset before each so a
    // prior failed handshake (or candidate) can't bleed into the next.
    await _engine.reset()
    let socket = try Socket(
      ring: _ring,
      domain: deviceAddress.family,
      type: Glibc.SOCK_STREAM,
      protocol: 0
    )
    if deviceAddress.family == AF_INET || deviceAddress.family == AF_INET6 {
      try socket.setTcpNoDelay()
    }
    do {
      try await socket.connect(to: deviceAddress)
      // before the handshake, so that disconnecting during it finds the socket
      _socket.withLock { $0 = socket }
      let (read, write) = Self.transportClosures(socket)
      try await _engine.handshake(read: read, write: write)
    } catch {
      // Drop the socket so a failed handshake doesn't leave half-init
      // transport state visible to later operations.
      _socket.withLock { $0 = nil }
      throw (error as? Errno)?.mappedError ?? error
    }
  }

  override public func disconnectDevice() async throws {
    let socket = _socket.withLock { (slot: inout Socket?) -> Socket? in
      let s = slot
      slot = nil
      return s
    }
    if let socket {
      let (read, write) = Self.transportClosures(socket)
      try? await _engine.shutdown(read: read, write: write)
    }
    try await super.disconnectDevice()
  }

  override public func read(_ length: Int, awaitingAllRead: Bool) async throws -> Data {
    guard let socket = _socket.withLock({ $0 }) else {
      throw Ocp1Error.notConnected
    }
    let (read, write) = Self.transportClosures(socket)
    do {
      return try await _engine.read(
        length,
        awaitingAllRead: awaitingAllRead,
        read: read,
        write: write
      )
    } catch let error as Errno {
      throw error.mappedError
    }
  }

  override public func write(_ data: Data) async throws -> Int {
    guard let socket = _socket.withLock({ $0 }) else {
      throw Ocp1Error.notConnected
    }
    let (read, write) = Self.transportClosures(socket)
    do {
      return try await _engine.write(data, read: read, write: write)
    } catch let error as Errno {
      throw error.mappedError
    }
  }

  /// Wrap a `Socket` (Sendable value type) in the @Sendable read/write
  /// closures the engine pumps through.
  private static func transportClosures(
    _ socket: Socket
  ) -> (
    read: @Sendable (Int) async throws -> Data,
    write: @Sendable (Data) async throws -> Void
  ) {
    let read: @Sendable (Int) async throws -> Data = { count in
      try await Data(socket.read(count: count, awaitingAllRead: false))
    }
    let write: @Sendable (Data) async throws -> Void = { data in
      _ = try await socket.write(Array(data), count: data.count, awaitingAllWritten: true)
    }
    return (read, write)
  }
}

#endif
