//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIServer


extension Controller {
    func registerParticipantNotificationDevice(
        _ input: Operations.RegisterParticipantNotificationDevice.Input
    ) async throws -> Operations.RegisterParticipantNotificationDevice.Output {
        guard case .json(let body) = input.body else { throw ServerError.invalidRequestBody }
        try await refreshNotificationService.register(deviceToken: body.deviceToken)
        return .noContent(.init())
    }
}
