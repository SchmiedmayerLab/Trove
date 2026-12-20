//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// Stable ancestry and enrollment incarnation are part of the canonical key.
enum RecoveryScopeID: Codable, Hashable, Comparable, Sendable {
    case team(UUID)
    case study(team: UUID, study: UUID)
    case enrollment(team: UUID, study: UUID, participant: UUID, enrollment: UUID)
    case participant(UUID)
    case source(participant: UUID, source: UUID)
    case installation(participant: UUID, source: UUID, registration: UUID)
    case studyArtifact(team: UUID, study: UUID, artifact: UUID)
    case sourceArtifact(participant: UUID, source: UUID, artifact: UUID)
    case providerRegistration(UUID)
    case providerConnection(registration: UUID, participant: UUID, source: UUID, connection: UUID)
    case inferenceRoute(UUID)
    case inferenceConnection(team: UUID, route: UUID, connection: UUID)
    case browserSession(RecoveryBrowserSession)

    /// Installations use their participant namespace. Browser sessions use both halves of the native digest.
    struct LockIdentity: Hashable, Comparable, Sendable {
        let kind: Int
        let id: UUID
        let namespace: UUID

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.kind, lhs.id.uuidString, lhs.namespace.uuidString) < (rhs.kind, rhs.id.uuidString, rhs.namespace.uuidString)
        }
    }

    var lockIdentity: LockIdentity {
        switch self {
        case .browserSession(let session): .init(kind: 11, id: session.id, namespace: session.namespace)
        case .team(let id): .init(kind: 0, id: id, namespace: id)
        case .study(_, let id): .init(kind: 1, id: id, namespace: id)
        case .enrollment(_, _, _, let id): .init(kind: 2, id: id, namespace: id)
        case .participant(let id): .init(kind: 3, id: id, namespace: id)
        case .source(_, let id): .init(kind: 4, id: id, namespace: id)
        case let .installation(participant, _, id): .init(kind: 5, id: id, namespace: participant)
        case let .studyArtifact(_, _, id), let .sourceArtifact(_, _, id): .init(kind: 6, id: id, namespace: id)
        case .providerRegistration(let id): .init(kind: 7, id: id, namespace: id)
        case .providerConnection(_, _, _, let id): .init(kind: 8, id: id, namespace: id)
        case .inferenceRoute(let id): .init(kind: 9, id: id, namespace: id)
        case .inferenceConnection(_, _, let id): .init(kind: 10, id: id, namespace: id)
        }
    }

    var ancestors: Set<Self> {
        switch self {
        case .team, .participant, .providerRegistration, .inferenceRoute, .browserSession: []
        case .study(let team, _): [.team(team)]
        case let .enrollment(team, study, _, _), let .studyArtifact(team, study, _):
            [.team(team), .study(team: team, study: study)]
        case .source(let participant, _): [.participant(participant)]
        case let .installation(participant, source, _), let .sourceArtifact(participant, source, _):
            [.participant(participant), .source(participant: participant, source: source)]
        case let .providerConnection(registration, participant, source, _):
            [.providerRegistration(registration), .participant(participant), .source(participant: participant, source: source)]
        case let .inferenceConnection(team, route, _):
            [.team(team), .inferenceRoute(route)]
        }
    }

    private var teamID: UUID? {
        switch self {
        case .team(let team), .study(let team, _), .enrollment(let team, _, _, _), .studyArtifact(let team, _, _): team
        default: nil
        }
    }

    private var studyID: UUID? {
        switch self {
        case .study(_, let study), .enrollment(_, let study, _, _): study
        default: nil
        }
    }

    /// Preserve the original journal order for team, study and enrollment operations.
    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.lockIdentity.kind >= 3 || rhs.lockIdentity.kind >= 3 {
            if lhs.lockIdentity != rhs.lockIdentity {
                return lhs.lockIdentity < rhs.lockIdentity
            }
            return lhs.ancestors.sorted().lexicographicallyPrecedes(rhs.ancestors.sorted())
        }
        if lhs.teamID != rhs.teamID {
            return (lhs.teamID?.uuidString ?? "") < (rhs.teamID?.uuidString ?? "")
        }
        if lhs.studyID == rhs.studyID {
            switch (lhs, rhs) {
            case let (.enrollment(_, _, left, first), .enrollment(_, _, right, second)):
                return (left.uuidString, first.uuidString) < (right.uuidString, second.uuidString)
            case (.study, .enrollment): return true
            default: return false
            }
        }
        return (lhs.studyID?.uuidString ?? "") < (rhs.studyID?.uuidString ?? "")
    }
}
