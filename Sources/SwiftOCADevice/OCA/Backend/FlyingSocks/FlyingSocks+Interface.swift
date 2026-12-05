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

#if canImport(FlyingSocks)

import FlyingSocks
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif
import SystemPackage

package extension FlyingSocks.Socket {
  /// Binds the socket of address family `family` to the network interface `name`, before it
  /// is bound to an address, so that it serves only what arrives on that interface: Linux and
  /// Android's `SO_BINDTODEVICE`, Darwin's `IP_BOUND_IF` / `IPV6_BOUND_IF`. Throws `ENODEV` if
  /// there is no such interface, `EINVAL` for an empty name or one of `IFNAMSIZ` bytes or more
  /// (which the kernel would unbind or cut short), `EAFNOSUPPORT` on Darwin for a family other
  /// than IPv4 or IPv6; on other platforms, `Errno.notSupported`.
  func bind(toInterface name: String, family: sa_family_t) throws {
    #if os(Linux) || os(Android)
    guard !name.isEmpty, name.utf8.count < Int(IFNAMSIZ) else { throw Errno.invalidArgument }
    let result = name.withCString {
      setsockopt(file.rawValue, SOL_SOCKET, SO_BINDTODEVICE, $0, socklen_t(strlen($0)))
    }
    guard result == 0 else { throw Errno(rawValue: errno) }
    #elseif canImport(Darwin)
    guard !name.isEmpty, name.utf8.count < Int(IFNAMSIZ) else { throw Errno.invalidArgument }
    // the index is resolved once, as Linux resolves the name: an interface made again is not
    // followed
    var index = CInt(bitPattern: if_nametoindex(name))
    guard index != 0 else { throw Errno(rawValue: ENODEV) }
    let level: CInt
    let option: CInt
    switch family {
    case sa_family_t(AF_INET): (level, option) = (IPPROTO_IP, IP_BOUND_IF)
    case sa_family_t(AF_INET6): (level, option) = (IPPROTO_IPV6, IPV6_BOUND_IF)
    default: throw Errno(rawValue: EAFNOSUPPORT)
    }
    let result = setsockopt(
      file.rawValue,
      level,
      option,
      &index,
      socklen_t(MemoryLayout<CInt>.size)
    )
    guard result == 0 else { throw Errno(rawValue: errno) }
    #else
    throw Errno.notSupported
    #endif
  }
}

#endif
