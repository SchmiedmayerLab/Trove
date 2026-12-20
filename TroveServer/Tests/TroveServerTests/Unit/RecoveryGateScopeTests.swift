// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


struct RecoveryGateScopeTests {
    @Test
    func typedAncestryAndOrder() throws {
        let participant = UUID(), source = UUID(), registration = UUID(), artifact = UUID()
        let team = UUID(), study = UUID(), studyArtifact = UUID()
        let sourceKey = RecoveryScopeID.source(participant: participant, source: source)
        let installation = RecoveryScopeID.installation(participant: participant, source: source, registration: registration)
        let recording = RecoveryScopeID.sourceArtifact(participant: participant, source: source, artifact: artifact)
        let publication = RecoveryScopeID.studyArtifact(team: team, study: study, artifact: studyArtifact)
        let scopes = try RecoveryGateScopes(read: [sourceKey, installation], write: [recording, publication, sourceKey])
        #expect(scopes.read == [.team(team), .study(team: team, study: study), .participant(participant), installation])
        #expect(scopes.write == [sourceKey, recording, publication])
        let keys = scopes.read.union(scopes.write)
        let ordered = keys.sorted { $0.lockIdentity < $1.lockIdentity }
        #expect(ordered.map(\.lockIdentity.kind) == [0, 1, 3, 4, 5, 6, 6])
        for key in ordered {
            #expect(key.ancestors.allSatisfy { $0.lockIdentity < key.lockIdentity })
        }
        #expect(try RecoveryGateScopes(json: scopes.json) == scopes)
        #expect(try RecoveryGateScopes(journal: scopes.journal) == scopes)
        let bytes = try RecoveryJournalEncoding.encode(scopes.journal)
        #expect(try RecoveryJournalEncoding.decode(RecoveryJournalScopes.self, from: bytes) == scopes.journal)
    }

    @Test
    func conflictingAncestryAndInstallationNamespace() throws {
        let participant = UUID(), other = UUID(), source = UUID(), artifact = UUID(), registration = UUID()
        #expect(throws: RecoveryGateError.invalid) {
            try RecoveryGateScopes(read: [.source(participant: participant, source: source), .source(participant: other, source: source)])
        }
        #expect(throws: RecoveryGateError.invalid) {
            try RecoveryGateScopes(write: [
                .sourceArtifact(participant: participant, source: source, artifact: artifact),
                .studyArtifact(team: UUID(), study: UUID(), artifact: artifact)
            ])
        }
        let first = RecoveryScopeID.installation(participant: participant, source: source, registration: registration)
        let second = RecoveryScopeID.installation(participant: other, source: UUID(), registration: registration)
        #expect(first.lockIdentity != second.lockIdentity)
        #expect(try RecoveryGateScopes(write: [first, second]).write == [first, second])
        #expect(throws: RecoveryGateError.invalid) {
            try RecoveryGateScopes(write: [first, .installation(participant: participant, source: UUID(), registration: registration)])
        }
    }

    @Test
    func preservesLegacyRowsAndRejectsNewMembershipScopes() throws {
        let team = UUID(), study = UUID(), participant = UUID(), enrollment = UUID()
        let rows = """
            [{"team":"\(team)","writing":false},
             {"team":"\(team)","study":"\(study)","writing":false},
             {"team":"\(team)","study":"\(study)","participant":"\(participant)","enrollment":"\(enrollment)","writing":true}]
            """
        let scopes = try RecoveryGateScopes(write: [.enrollment(team: team, study: study, participant: participant, enrollment: enrollment)])
        #expect(try RecoveryGateScopes(json: rows) == scopes)
        #expect(try !scopes.json.contains("source"))
        #expect(throws: RecoveryJournalError.invalidRecord) {
            try RecoveryJournalScopes(read: [.participant(participant)], write: [.team(team)]).validate(team: team)
        }
        let invalid = """
            [{"team":"\(team)","participant":"\(participant)","writing":false}]
            """
        #expect(throws: RecoveryGateError.invalid) { try RecoveryGateScopes(json: invalid) }
    }
}
