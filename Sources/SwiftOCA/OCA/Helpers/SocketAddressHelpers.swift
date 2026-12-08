#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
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

/// An IPv4 or IPv6 socket address copied out of memory holding a whole `sockaddr_in` or
/// `sockaddr_in6`, at any alignment. Only the family is read before the size is known, so a
/// pointer typed `sockaddr` is never dereferenced for a family larger than `sockaddr`.
package enum InetSocketAddress {
  case inet(sockaddr_in)
  case inet6(sockaddr_in6)

  package enum Refusal: Error {
    /// neither AF_INET nor AF_INET6
    case unsupportedFamily
    /// shorter than the family's own structure
    case shortAddress
  }

  /// The family of the socket address at `address`, read without copying a `sockaddr`.
  package static func family(at address: UnsafeRawPointer) -> sa_family_t {
    address.loadUnaligned(fromByteOffset: familyOffset, as: sa_family_t.self)
  }

  /// Throws `shortAddress` if `length`, when given, does not cover the family's structure.
  package init(_ address: UnsafeRawPointer, length: Int? = nil) throws(Refusal) {
    guard length.map({ $0 >= Self.familyOffset + MemoryLayout<sa_family_t>.size }) ?? true
    else { throw .shortAddress }

    switch Int32(Self.family(at: address)) {
    case Int32(AF_INET):
      try Self.check(length, covers: sockaddr_in.self)
      self = .inet(address.loadUnaligned(as: sockaddr_in.self))
    case Int32(AF_INET6):
      try Self.check(length, covers: sockaddr_in6.self)
      self = .inet6(address.loadUnaligned(as: sockaddr_in6.self))
    default:
      throw .unsupportedFamily
    }
  }

  /// The size of the family's structure, as `getnameinfo` and `bind` want it.
  package var length: socklen_t {
    switch self {
    case .inet: socklen_t(MemoryLayout<sockaddr_in>.size)
    case .inet6: socklen_t(MemoryLayout<sockaddr_in6>.size)
    }
  }

  private static let familyOffset = MemoryLayout<sockaddr>.offset(of: \.sa_family)!

  private static func check<T>(_ length: Int?, covers _: T.Type) throws(Refusal) {
    guard length.map({ $0 >= MemoryLayout<T>.size }) ?? true else { throw .shortAddress }
  }
}

package extension sockaddr_in6 {
  /// This address with bytes 2-3 of a link-local (fe80::/10) address cleared: Darwin's
  /// getifaddrs embeds the scope there (KAME), and they are zero in a link-local address
  /// (RFC 4291 section 2.5.6), so this changes nothing elsewhere.
  var withoutEmbeddedScope: sockaddr_in6 {
    var sin6 = self
    withUnsafeMutableBytes(of: &sin6.sin6_addr) { host in
      guard host[0] == 0xFE, host[1] & 0xC0 == 0x80 else { return }
      host[2] = 0
      host[3] = 0
    }
    return sin6
  }
}

package extension Data {
  var socketPresentationAddress: String? {
    guard let socketAddress = try? AnySocketAddress(bytes: Array(self)) else { return nil }
    return try? socketAddress.presentationAddress
  }
}

package extension SocketAddress {
  var _presentationAddress: String {
    (try? presentationAddress) ?? "unknown"
  }

  var bytes: [UInt8] {
    withSockAddr { sa, size in
      let buffer = UnsafeBufferPointer(
        start: UnsafePointer<UInt8>(OpaquePointer(sa)),
        count: Int(size)
      )
      return Array(buffer)
    }
  }

  var data: Data {
    Data(bytes)
  }
}
