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

@_spi(SwiftOCAPrivate) import SwiftOCA

/// Every `OcaMethodDescriptor` a client class declares, by class, for the naming oracle
/// and the device sweep. `ClientMethodDescriptorTests` checks it against the sources.
enum ClientMethodDescriptors {
  typealias Entry = (name: String, descriptor: OcaAnyMethodDescriptor)

  static func all() async -> [(type: OcaRoot.Type, descriptors: [Entry])] {
    var all = [ObjectIdentifier: (type: OcaRoot.Type, descriptors: [Entry])]()
    for (_, type) in await OcaClassRegistry.shared.registeredClasses {
      var current: OcaRoot.Type? = type
      while let type = current, all[ObjectIdentifier(type)] == nil {
        let parent = _getSuperclass(type) as? OcaRoot.Type
        // a class lists its own after its parent's
        let own = type.methodDescriptors.dropFirst(parent?.methodDescriptors.count ?? 0)
        all[ObjectIdentifier(type)] = (type, own.map { (ModelNaming.lowerCamel($0.name), $0) })
        current = parent
      }
    }
    return all.values.filter { !$0.descriptors.isEmpty }
      .sorted { "\($0.type)" < "\($1.type)" }
  }
}
