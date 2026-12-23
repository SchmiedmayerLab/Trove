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

    /// The plaintext code, erased when the code is redeemed or deleted.
    @OptionalField(key: "code") var code: String?

    @Field(key: "credential_verifier") var credentialVerifier: String

    @OptionalField(key: "expires_at") var expiresAt: Date?

    @OptionalField(key: "retired_at") var retiredAt: Date?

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

    /// Keeps a retired code from being issued again. Codes are too short for the hash to protect them.
    static func verifier(_ code: String) -> String {
        SHA256.hash(data: Data("trove.invitation-code.v1:\(code)".utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
