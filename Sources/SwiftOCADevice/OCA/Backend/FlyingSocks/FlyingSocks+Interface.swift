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
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif
import SystemPackage

package extension FlyingSocks.Socket {
  /// Binds the socket to the network interface `name` (`SO_BINDTODEVICE`), before it is
  /// bound to an address, so that it serves only what arrives on that interface. Throws
  /// `ENODEV` if there is no such interface, `EINVAL` for an empty name or one of `IFNAMSIZ`
  /// bytes or more (which the kernel would unbind or cut short); on platforms other than
  /// Linux and Android, `Errno.notSupported`.
  func bind(toInterface name: String) throws {
    #if os(Linux) || os(Android)
    guard !name.isEmpty, name.utf8.count < Int(IFNAMSIZ) else { throw Errno.invalidArgument }
    let result = name.withCString {
      setsockopt(file.rawValue, SOL_SOCKET, SO_BINDTODEVICE, $0, socklen_t(strlen($0)))
    }
    guard result == 0 else { throw Errno(rawValue: errno) }
    #else
    throw Errno.notSupported
    #endif
  }
}

#endif
