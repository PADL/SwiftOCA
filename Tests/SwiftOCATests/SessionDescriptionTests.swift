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

import Foundation
@testable import SwiftOCA
import XCTest

final class SessionDescriptionTests: XCTestCase {
  private typealias SessionDescription = MediaStreamSDP.SessionDescription

  private let text = "v=0\r\no=- 1 1 IN IP4 10.0.0.1\r\ns=A = m=1\r\nt=0 0\r\na=group:DUP p s\r\n"
    + "m=audio 5004 RTP/AVP 97\r\nc=IN IP4 239.1.1.1/32\r\na=x-unknown\r\na=mid:p\r\n"
    + "m=audio 5006/2 RTP/AVP 97\r\nc=IN IP4 239.1.1.2\r\na=mid:s\r\n"

  func testADescriptionIsWrittenAsItWasRead() {
    let description = SessionDescription(sdpString: text)
    XCTAssertEqual(description.sdpString, text)
    XCTAssertEqual(
      SessionDescription(sdpString: text.replacingOccurrences(of: "\r\n", with: "\n")), description
    )
    XCTAssertEqual(SessionDescription(sdpString: "").sdpString, "")
  }

  func testLinesAreReadFromTheirSection() {
    let description = SessionDescription(sdpString: text)
    XCTAssertEqual(description.session.value("s"), "A = m=1")
    XCTAssertEqual(description.media.map(\.port), [5004, 5006])
    XCTAssertEqual(description.media.map { $0.ip4Connection?.address }, ["239.1.1.1", "239.1.1.2"])
    XCTAssertEqual(description.media.map { $0.ip4Connection?.timeToLive }, [32, nil])
    XCTAssertEqual(description.media.map { $0.attribute("mid") }, ["p", "s"])
    XCTAssertNil(description.session.attribute("mid"))
    XCTAssertNil(description.session.ip4Connection)
    XCTAssertNil(description.session.port)
  }

  func testAnAttributeIsAddedAtTheEndOfItsSection() {
    var description = SessionDescription(sdpString: text)
    description.session.append(attribute: "tool", "x")
    XCTAssertEqual(
      description.sdpString,
      text.replacingOccurrences(of: "DUP p s\r\n", with: "DUP p s\r\na=tool:x\r\n")
    )
  }
}
