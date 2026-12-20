//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import Foundation


final class InvitationCode: Model, @unchecked Sendable {
    static let schema = "invitation_codes"

    @ID(key: .id) var id: UUID?

    @Parent(key: "study_id") var study: Study

    @Field(key: "code") var code: String

    @Field(key: "credential_verifier") var credentialVerifier: String

    @OptionalField(key: "expires_at") var expiresAt: Date?

    @Timestamp(key: "created_at", on: .create) var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update) var updatedAt: Date?

    @OptionalChild(for: \.$invitationCode) var enrollment: Enrollment?

    init() {}

    init(
        studyId: UUID,
        code: String,
        expiresAt: Date? = nil,
        id: UUID? = nil
    ) {
        self.id = id
        self.$study.id = studyId
        self.code = code
        self.credentialVerifier = Self.verifier(code)
        self.expiresAt = expiresAt
    }

    /// A uniqueness check only, never an authentication verifier. Short retired codes are no longer usable.
    static func verifier(_ code: String) -> String {
        SHA256.hash(data: Data("trove.invitation-code.v1:\(code)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func retiredMarker(_ id: UUID) -> String {
        "retired:\(id.uuidString.lowercased())"
    }
}


extension QueryBuilder where Model == InvitationCode {
    /// Filters to only unexpired invitation codes.
    func filterNotExpired() -> Self {
        self.group(.or) { group in
            group.filter(\.$expiresAt == nil)
            group.filter(\.$expiresAt > Date())
        }
    }
}
