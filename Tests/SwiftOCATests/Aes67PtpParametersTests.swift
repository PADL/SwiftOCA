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

@testable import SwiftOCA
import XCTest

final class Aes67PtpParametersTests: XCTestCase {
  func testTheRecord() throws {
    var parameters = Aes67PtpParameters(domainNumber: 127, slaveOnly: true)
    parameters.grandmasterIdentity = Aes67PtpParameters.clockIdentity(0x0001_22FF_FE33_4455)
    let record = try parameters.record
    XCTAssertEqual(
      record,
      #"{"_OCA.IEEE1588Version":"2008","_OCA.ProfileID":"00-0B-5E-00-01-00","#
        + #""_OCA.ProfileVersion":"1.0","defaultDS.domain-number":127,"#
        + #""defaultDS.slave-only":true,"parentDS.grandmaster-identity":"00-01-22-FF-FE-33-44-55"}"#
    )
    XCTAssertEqual(try Aes67PtpParameters(record: record), parameters)
  }

  func testDSCPOfEventMessages() throws {
    let current = Aes67PtpParameters(dscpEvent: 46)
    XCTAssertTrue(try current.record.contains(#""_PADL.dscp_event":46"#))
    XCTAssertEqual(try Aes67PtpParameters(record: current.record), current)
    XCTAssertEqual(
      try current.applying(#"{"_PADL.dscp_event":56}"#),
      Aes67PtpParameters(dscpEvent: 56)
    )
    XCTAssertEqual(try current.applying(#"{"defaultDS.domain-number":0}"#), current)
    XCTAssertFalse(try Aes67PtpParameters().record.contains("dscp"))
  }

  func testAControllerReadsADevicesRecord() throws {
    let parameters =
      try Aes67PtpParameters(record: #"{"defaultDS.domain-number":5,"defaultDS.priority1":128}"#)
    XCTAssertEqual(parameters.domainNumber, 5)
    XCTAssertNil(parameters.profileID)
    XCTAssertNil(parameters.slaveOnly)
    XCTAssertThrowsError(try Aes67PtpParameters(record: "[]"))
  }

  func testApplyingAControllersRecord() throws {
    let current = Aes67PtpParameters(
      grandmasterIdentity: "00-11-22-FF-FE-33-44-55", slaveOnly: false
    )
    var expected = current
    expected.domainNumber = 127
    let changed = try current.applying(#"{"defaultDS.domain-number":127}"#)
    XCTAssertEqual(changed, expected)
    XCTAssertEqual(try changed.applying("{}"), changed)
    XCTAssertEqual(try changed.applying(changed.record), changed)

    // read-only parameters are ignored
    XCTAssertEqual(
      try current.applying(
        #"{"_OCA.ProfileID":"other","defaultDS.domain-number":127,"parentDS.grandmaster-identity":"other"}"#
      ),
      expected
    )

    for bad in [
      "", "[]", #"{"defaultDS.priority1":128}"#, #"{"defaultDS.domain-number":256}"#,
      #"{"defaultDS.domain-number":"127"}"#, #"{"defaultDS.slave-only":1}"#,
    ] {
      XCTAssertThrowsError(try current.applying(bad), bad) {
        XCTAssertEqual($0 as? Ocp1Error, .status(.parameterError), bad)
      }
    }
  }
}
