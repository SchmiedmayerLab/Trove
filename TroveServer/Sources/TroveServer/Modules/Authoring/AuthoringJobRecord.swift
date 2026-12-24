// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import TroveAPIServer


final class AuthoringJobRecord: Model, @unchecked Sendable {
    struct PassageMap: Codable, Sendable {
        let passages: [Components.Schemas.AuthoringPassage]
        let extractorIdentity: String
    }

    static let schema = "authoring_jobs"
    /// States that no longer hold the document and accept no further work.
    static let erasedStates: [Components.Schemas.AuthoringState] = [.cancelled, .expired, .revoked]

    @ID(key: .id) var id: UUID?
    @Field(key: "study_id") var studyID: UUID
    @Field(key: "owner_key") var ownerKey: String
    @OptionalField(key: "delegation_id") var delegationID: UUID?
    @Field(key: "request_id") var requestID: UUID
    @Field(key: "base_revision") var baseRevision: UUID
    @Field(key: "format") var format: Components.Schemas.AuthoringFormat
    @Field(key: "source_digest") var digest: String
    @OptionalField(key: "source_bytes") var source: Data?
    @Field(key: "work_until") var workUntil: Date
    @Field(key: "status") var status: Components.Schemas.AuthoringState
    @OptionalField(key: "passages") var passages: Data?
    @OptionalField(key: "attempt") var attempt: UUID?
    @OptionalField(key: "lease_until") var leaseUntil: Date?

    @OptionalField(key: "candidate") var candidate: Data?
    @OptionalField(key: "applied_revision") var appliedRevision: UUID?
    @OptionalField(key: "revoked_at") var revokedAt: Date?

    var reviewSHA256: String? {
        candidate.map(FHIRValidationClient.digest)
    }

    var isErased: Bool {
        Self.erasedStates.contains(status)
    }

    /// Discards the document and everything derived from it. The digest, format and revision remain.
    func erase(as state: Components.Schemas.AuthoringState) {
        status = state
        source = nil
        passages = nil
        candidate = nil
        attempt = nil
        leaseUntil = nil
    }

    func requireOpen() throws {
        guard workUntil > Date() else { throw ServerError.conflict("Authoring job expired") }
    }

    func verifiedSource() throws -> Data {
        guard let source, FHIRValidationClient.digest(source) == digest else {
            throw ServerError.conflict("Authoring source does not match its digest")
        }
        return source
    }

    func reviewedCandidate() throws -> Components.Schemas.AuthoringCandidate? {
        try candidate.map { try JSONDecoder().decode(Components.Schemas.AuthoringCandidate.self, from: $0) }
    }

    func response() throws -> Components.Schemas.AuthoringJob {
        let map = try passages.map { try JSONDecoder().decode(PassageMap.self, from: $0) }
        return try .init(
            id: requireId().uuidString,
            studyId: studyID.uuidString,
            baseRevision: baseRevision.uuidString,
            format: format,
            sourceDigest: digest,
            status: status,
            passages: map?.passages,
            extractorIdentity: map?.extractorIdentity,
            candidate: reviewedCandidate(),
            reviewSHA256: reviewSHA256,
            appliedRevision: appliedRevision?.uuidString
        )
    }
}
