//
// Copyright (c) 2026 PADL Software Pty Ltd
//
// Licensed under the Apache License, Version 2.0 (the License);
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//

#if os(Linux)
#if canImport(COpenSSL) && canImport(IORing)

import COpenSSL
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// A self-signed ECDSA P-384 certificate minted in-process with OpenSSL's
/// EVP and X509 APIs, shaped like an 802.1AR-style device certificate: no
/// extensions, subject == issuer, caller-chosen validity window.
struct TLSCertificateFixture {
  let certificatePEM: Data
  let privateKeyPEM: Data
  let certificateDER: Data
  /// DER SubjectPublicKeyInfo of the key, via `i2d_PUBKEY`.
  let subjectPublicKeyInfo: Data
  /// SHA-256 over `subjectPublicKeyInfo` (RFC 7469 pin-sha256).
  let publicKeyPin: Data

  /// `notBefore` / `notAfter` are ASN.1 times, `YYYYMMDDHHMMSSZ`.
  init(
    commonName: String = "ocp1-device",
    notBefore: String = "20260101000000Z",
    notAfter: String = "99991231235959Z"
  ) throws {
    let pkey = try Self.generateP384Key()
    defer { EVP_PKEY_free(pkey) }
    let cert = try Self.makeCertificate(
      pkey: pkey,
      commonName: commonName,
      notBefore: notBefore,
      notAfter: notAfter
    )
    defer { X509_free(cert) }

    certificatePEM = try Self.pem { PEM_write_bio_X509($0, cert) }
    privateKeyPEM = try Self.pem { PEM_write_bio_PrivateKey($0, pkey, nil, nil, 0, nil, nil) }
    certificateDER = try Self.der { i2d_X509(cert, $0) }
    subjectPublicKeyInfo = try Self.der { i2d_PUBKEY(pkey, $0) }
    publicKeyPin = Self.sha256(subjectPublicKeyInfo)
  }

  private static func generateP384Key() throws -> OpaquePointer {
    guard let pctx = EVP_PKEY_CTX_new_from_name(nil, "EC", nil) else { throw fixtureError() }
    defer { EVP_PKEY_CTX_free(pctx) }
    var pkey: OpaquePointer?
    guard EVP_PKEY_keygen_init(pctx) == 1,
          EVP_PKEY_CTX_set_group_name(pctx, "P-384") == 1,
          EVP_PKEY_keygen(pctx, &pkey) == 1,
          let pkey
    else { throw fixtureError() }
    return pkey
  }

  private static func makeCertificate(
    pkey: OpaquePointer,
    commonName: String,
    notBefore: String,
    notAfter: String
  ) throws -> OpaquePointer {
    guard let cert = X509_new() else { throw fixtureError() }
    let name = X509_get_subject_name(cert)
    guard X509_set_version(cert, 2) == 1,
          ASN1_INTEGER_set(X509_get_serialNumber(cert), 1) == 1,
          ASN1_TIME_set_string(X509_getm_notBefore(cert), notBefore) == 1,
          ASN1_TIME_set_string(X509_getm_notAfter(cert), notAfter) == 1,
          X509_set_pubkey(cert, pkey) == 1,
          X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, commonName, -1, -1, 0) == 1,
          X509_set_issuer_name(cert, name) == 1,
          X509_sign(cert, pkey, EVP_sha384()) > 0
    else {
      X509_free(cert)
      throw fixtureError()
    }
    return cert
  }

  private static func pem(_ write: (OpaquePointer) -> CInt) throws -> Data {
    guard let bio = BIO_new(BIO_s_mem()) else { throw fixtureError() }
    defer { BIO_free(bio) }
    guard write(bio) == 1 else { throw fixtureError() }
    var bytes = [UInt8](repeating: 0, count: COpenSSL_BIO_pending(bio))
    let count = BIO_read(bio, &bytes, CInt(bytes.count))
    return Data(bytes.prefix(Int(max(count, 0))))
  }

  private static func der(
    _ encode: (UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?) -> CInt
  ) throws -> Data {
    let length = encode(nil)
    guard length > 0 else { throw fixtureError() }
    var bytes = [UInt8](repeating: 0, count: Int(length))
    let written = bytes.withUnsafeMutableBufferPointer { buf -> CInt in
      var cursor = buf.baseAddress
      return encode(&cursor)
    }
    guard written == length else { throw fixtureError() }
    return Data(bytes)
  }

  static func sha256(_ data: Data) -> Data {
    var digest = [UInt8](repeating: 0, count: 32)
    var length: CUnsignedInt = 0
    _ = data.withUnsafeBytes { raw in
      EVP_Digest(raw.baseAddress, raw.count, &digest, &length, EVP_sha256(), nil)
    }
    return Data(digest.prefix(Int(length)))
  }

  private static func fixtureError() -> TLSCertificateFixtureError {
    TLSCertificateFixtureError(code: ERR_get_error())
  }
}

/// OpenSSL could not mint the fixture; `code` is the first queued error.
struct TLSCertificateFixtureError: Error {
  let code: UInt
}

#endif
#endif
