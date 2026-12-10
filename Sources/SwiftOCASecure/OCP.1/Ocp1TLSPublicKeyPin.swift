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

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(SwiftASN1)
import SwiftASN1
#endif

/// Locates the SubjectPublicKeyInfo in a DER X.509 certificate, the input
/// to an RFC 7469 pin-sha256, for backends (Security.framework) that do not
/// expose it.
package enum Ocp1TLSPublicKeyPin {
  /// The DER SubjectPublicKeyInfo of `certificate`, or `nil` when it is not
  /// a DER Certificate (RFC 5280 section 4.1) or SwiftASN1 is not in the
  /// build (an embedded build), in which case pinning refuses every peer.
  package static func subjectPublicKeyInfo(inCertificate certificate: Data) -> Data? {
    #if canImport(SwiftASN1)
    guard let root = try? DER.parse(Array(certificate)),
          var certificateFields = sequenceFields(root),
          let tbsCertificate = certificateFields.next(),
          var tbsFields = sequenceFields(tbsCertificate),
          var field = tbsFields.next()
    else { return nil }
    if field.identifier == versionIdentifier {
      guard let next = tbsFields.next() else { return nil }
      field = next
    }
    // serialNumber, signature, issuer, validity and subject precede it
    for identifier in [ASN1Identifier.integer, .sequence, .sequence, .sequence, .sequence] {
      guard field.identifier == identifier, let next = tbsFields.next() else { return nil }
      field = next
    }
    guard field.identifier == .sequence else { return nil }
    return Data(field.encodedBytes)
    #else
    nil
    #endif
  }

  #if canImport(SwiftASN1)
  /// TBSCertificate's `version [0] EXPLICIT`.
  private static let versionIdentifier = ASN1Identifier(
    tagWithNumber: 0,
    tagClass: .contextSpecific
  )

  /// The child nodes of a SEQUENCE, `nil` for any other node.
  private static func sequenceFields(_ node: ASN1Node) -> ASN1NodeCollection.Iterator? {
    guard node.identifier == .sequence, case let .constructed(fields) = node.content else {
      return nil
    }
    return fields.makeIterator()
  }
  #endif
}
