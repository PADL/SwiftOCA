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

public extension MediaStreamSDP {
  /// The text of an SDP as its session section and media sections (RFC 8866 §5). Every line is
  /// kept, so a description can be read, added to and written back without losing what
  /// `MediaStreamSDP` has no field for.
  struct SessionDescription: Sendable, Equatable {
    /// A run of lines, without their line endings: a media section's first is its "m=" line.
    public struct Section: Sendable, Equatable {
      public var lines: [String]

      public init(lines: [String] = []) {
        self.lines = lines
      }

      /// The value of the first line of a type: that of "c=IN IP4 239.0.0.1" is "IN IP4 239.0.0.1".
      public func value(_ type: Character) -> String? {
        lines.first { $0.hasPrefix("\(type)=") }.map { String($0.dropFirst(2)) }
      }

      /// The value of the first "a=<name>:<value>" attribute.
      public func attribute(_ name: String) -> String? {
        let prefix = "a=\(name):"
        return lines.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
      }

      /// Adds an "a=<name>:<value>" attribute at the end, where a section has its attributes.
      public mutating func append(attribute name: String, _ value: String) {
        lines.append("a=\(name):\(value)")
      }

      /// The address and TTL of the "c=IN IP4 <address>[/<ttl>]" line.
      public var ip4Connection: (address: String, timeToLive: UInt8?)? {
        let fields = value("c")?.split(separator: " ") ?? []
        guard fields.count >= 3, fields[1] == "IP4" else { return nil }
        let address = fields[2].split(separator: "/")
        return address.first.map { (String($0), address.count > 1 ? UInt8(address[1]) : nil) }
      }

      /// The port of the "m=<media> <port>[/<count>] <proto> <fmt>" line.
      public var port: UInt16? {
        let fields = value("m")?.split(separator: " ") ?? []
        return fields.count > 1 ? fields[1].split(separator: "/").first.flatMap { UInt16($0) } : nil
      }
    }

    public var session: Section
    public var media: [Section]

    public init(session: Section, media: [Section]) {
      self.session = session
      self.media = media
    }

    public init(sdpString: OcaSDPString) {
      self.init(session: Section(), media: [])
      // a CRLF pair is one Character, so match any newline rather than its parts
      for line in sdpString.split(whereSeparator: \.isNewline).map(String.init) {
        if line.hasPrefix("m=") {
          media.append(Section(lines: [line]))
        } else if media.isEmpty {
          session.lines.append(line)
        } else {
          media[media.count - 1].lines.append(line)
        }
      }
    }

    /// The text, with the CRLF line endings RFC 8866 §5 requires.
    public var sdpString: OcaSDPString {
      ([session] + media).flatMap(\.lines).map { "\($0)\r\n" }.joined()
    }
  }
}
