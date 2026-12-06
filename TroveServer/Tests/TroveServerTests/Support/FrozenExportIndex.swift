// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPIServer
import TroveAPITypes
import VaporTesting


extension FrozenTaskExportTests {
    /// Every member of an executed export's index, following each continuation.
    static func index(_ path: String, app: Application, bearer: String) async throws -> [Components.Schemas.FrozenExportMember] {
        var members: [Components.Schemas.FrozenExportMember] = []
        var offset: Int? = 0
        while let current = offset {
            let page = try await app.sendRequest(.GET, path + "/records?offset=\(current)&limit=100") { $0.bearerAuth(bearer) }
            try #require(page.status == .ok)
            let index = try page.content.decode(Components.Schemas.FrozenExportPage.self)
            try #require(index.nextOffset.map { $0 > current } ?? true)
            members += index.members
            offset = index.nextOffset
        }
        return members
    }
}
