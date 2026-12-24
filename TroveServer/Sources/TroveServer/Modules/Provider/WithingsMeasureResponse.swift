//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

struct WithingsMeasureResponse: Decodable {
    struct Body: Decodable {
        let timezone: String
        let measuregrps: [Row]
        let more: Int
        let offset: Int64?
        let updatetime: ServerTime?
    }

    /// Withings documents `updatetime` as a string and sends a number.
    struct ServerTime: Decodable {
        let seconds: Int64

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let seconds = try? container.decode(Int64.self) {
                self.seconds = seconds
            } else if let seconds = Int64(try container.decode(String.self)) {
                self.seconds = seconds
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected a UNIX timestamp")
            }
        }
    }

    /// The date alone places a group. Whether the rest can be read matters only inside a consented window.
    struct Row: Decodable {
        private enum CodingKeys: String, CodingKey { case date }

        let date: Int64?
        let group: Group?

        init(from decoder: any Decoder) throws {
            date = try? decoder.container(keyedBy: CodingKeys.self).decode(Int64.self, forKey: .date)
            group = try? Group(from: decoder)
        }
    }

    struct Group: Decodable {
        enum CodingKeys: String, CodingKey {
            case grpid, attrib, date, created, modified, category, deviceid, model, measures
            case hashedDeviceID = "hash_deviceid"
        }

        struct Measure: Codable {
            let type: Int
            let value: Int64
            let unit: Int
        }
        let grpid: Int64
        let attrib: Int
        let date: Int64
        let created: Int64?
        let modified: Int64?
        let category: Int
        let deviceid: String?
        let hashedDeviceID: String?
        let model: String?
        let measures: [Measure]
    }

    let status: Int
    let body: Body?
}
