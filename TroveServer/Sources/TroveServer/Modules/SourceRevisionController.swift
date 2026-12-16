//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import TroveAPIServer
import TroveAPITypes


extension Controller {
    func getSourceRevision(_ input: Operations.GetSourceRevision.Input) async throws -> Operations.GetSourceRevision.Output {
        guard let sourceRevision else {
            throw ServerError(
                status: .serviceUnavailable, title: "Source Revision Unavailable", detail: "The server was built without a source revision"
            )
        }
        return .ok(.init(body: .json(.init(revision: sourceRevision.value))))
    }
}
