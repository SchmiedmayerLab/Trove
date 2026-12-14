//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation
import TroveAPITypes


enum EnrollmentStateTag {
    static func make(enrollmentID: UUID, version: Int64) -> String {
        "\"enrollment-\(enrollmentID.uuidString)-v\(version)\""
    }

    static func parse(_ value: String, enrollmentID: UUID) throws -> Int64 {
        let prefix = "\"enrollment-\(enrollmentID.uuidString)-v"
        guard value.hasPrefix(prefix), value.hasSuffix("\"") else {
            throw ServerError.badRequest("If-Match must contain the strong state tag for this enrollment")
        }
        let digits = value.dropFirst(prefix.count).dropLast()
        guard !digits.isEmpty, digits.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let version = Int64(digits), version > 0, String(version) == digits else {
            throw ServerError.badRequest("If-Match must contain a positive enrollment state version")
        }
        return version
    }
}


/// The semantic identity of one consent command, scoped to its authorized enrollment.
struct ConsentCommand: Sendable {
    let enrollmentID: UUID
    let commandID: UUID
    let expectedVersion: Int64
    let reviewedRevision: Int
    let reviewedBundleDigest: String?
    let proof: ConsentPresentationProof
    let responses: UserResponses
    let evidenceDigest: String
    /// What the client runs; not part of the receipt, so an exact retry does not need to repeat it.
    let capabilities: Components.Schemas.ClientCapabilities?

    init(
        enrollmentID: UUID,
        commandID: UUID,
        expectedVersion: Int64,
        reviewedRevision: Int,
        proof: ConsentPresentationProof,
        responses: UserResponses,
        evidence: Data,
        reviewedBundleDigest: String?,
        capabilities: Components.Schemas.ClientCapabilities?
    ) {
        self.enrollmentID = enrollmentID
        self.commandID = commandID
        self.expectedVersion = expectedVersion
        self.reviewedRevision = reviewedRevision
        self.reviewedBundleDigest = reviewedBundleDigest
        self.proof = proof
        self.responses = responses
        self.evidenceDigest = SHA256.hash(data: evidence).map { String(format: "%02x", $0) }.joined()
        self.capabilities = capabilities
    }

    func validateCapabilities() throws {
        guard let capabilities else {
            return
        }
        guard (1...16).contains(capabilities.definitionSchemaVersions.count),
              capabilities.definitionSchemaVersions.allSatisfy({ (1...64).contains($0.unicodeScalars.count) }),
              (1...16).contains(capabilities.executionCapabilities.count),
              capabilities.executionCapabilities.allSatisfy({ (1...128).contains($0.unicodeScalars.count) }) else {
            throw ServerError.badRequest("Client capabilities do not meet the declared array and string bounds")
        }
    }

    func validateReviewedBundle(for published: PublishedStudy, enrollment: Enrollment) throws {
        let adopting = reviewedRevision > enrollment.currentRevision
        if let reviewedBundleDigest {
            guard reviewedBundleDigest.utf8.count == 64,
                  reviewedBundleDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw ServerError.badRequest("reviewedBundleSha256 must be a lowercase SHA-256 digest")
            }
            guard reviewedBundleDigest == published.bundleDigest else {
                throw ServerError.conflict("The reviewed bundle digest does not match the published revision")
            }
        } else if adopting {
            throw ServerError.badRequest("Forward adoption requires reviewedBundleSha256")
        }
        guard adopting else {
            return
        }
        guard let capabilities, capabilities.definitionSchemaVersions.contains(published.definitionSchemaVersion),
              capabilities.executionCapabilities.contains(published.executionCapability) else {
            throw ServerError.conflict("The client does not declare the capabilities the reviewed revision requires")
        }
    }

    func validateNewSubmission(for enrollment: Enrollment) throws {
        guard enrollment.withdrawnAt == nil, enrollment.endsAt.map({ Date() < $0 }) ?? true else {
            throw ServerError.conflict("Cannot submit consent for a withdrawn or ended enrollment")
        }
        guard expectedVersion > 0, expectedVersion < Int64.max, enrollment.stateVersion == expectedVersion else {
            throw ServerError.preconditionFailed("Enrollment state changed before consent could be accepted")
        }
        guard reviewedRevision > 0, reviewedRevision >= enrollment.currentRevision else {
            throw ServerError.conflict("Consent cannot adopt an earlier enrollment revision")
        }
    }

    func replay(_ record: EnrollmentConsent) throws -> EnrollmentConsent {
        guard record.$enrollment.id == enrollmentID, record.commandID == commandID,
              expectedVersion > 0, expectedVersion < Int64.max,
              record.expectedEnrollmentVersion == expectedVersion,
              record.acceptedEnrollmentVersion == expectedVersion + 1,
              record.revision == reviewedRevision,
              record.reviewedBundleDigest == reviewedBundleDigest,
              !record.evidenceKey.isEmpty, record.evidenceDigest == evidenceDigest,
              record.presentationProof == proof, record.userResponses == responses
        else {
            throw ServerError.conflict("Consent command already exists with different or incomplete evidence")
        }
        return record
    }
}
