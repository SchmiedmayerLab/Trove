//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Grove
import GroveStudyDefinition
import SwiftUI
import TroveAPIClient
import TroveParticipant


/// The server's offer of a newer revision. Reading it never changes the enrollment; only accepted consent does.
@MainActor
@Observable
final class RevisionOfferModel: Module, EnvironmentAccessible {
    struct Transport {
        var session: @MainActor () -> KeycloakSessionSnapshot?
        var load: @MainActor (KeycloakSessionSnapshot, String) async throws -> Components.Schemas.RevisionOffer
    }

    /// What the app can do with an offer for the enrollment state it was read with.
    enum Availability: Equatable {
        case adoptable(revision: Int)
        case unsupported(revision: Int)
        case notEligible(revision: Int)
    }

    struct Selection: Equatable {
        let session: KeycloakSessionSnapshot
        let enrollmentID: String
        let studyID: UUID
        let currentRevision: Int
        let revision: Int
        let bundleSHA256: String
        let stateVersion: Int64
        let stateTag: String
        let requirements: Components.Schemas.RevisionCapabilities
        let clientCapabilities: Components.Schemas.ClientCapabilities

        func matches(_ offer: Components.Schemas.RevisionOffer) -> Bool {
            offer.enrollmentId.lowercased() == enrollmentID.lowercased()
                && offer.currentRevision == currentRevision && offer.offeredRevision == revision
                && offer.offeredBundleSha256 == bundleSHA256 && offer.capabilities == requirements
                && offer.enrollmentStateVersion == stateVersion && offer.enrollmentETag == stateTag
                && offer.reconsentRequired && offer.eligibility == .eligible
        }
    }

    /// The study definition schema versions and questionnaire execution capabilities this build runs. The consent
    /// command sends them, and the server refuses a forward adoption that needs others.
    static let clientCapabilities = Components.Schemas.ClientCapabilities(
        definitionSchemaVersions: ["\(StudyDefinition.schemaVersion)"],
        executionCapabilities: ["grove-questionnaire-core-v2"]
    )

    @ObservationIgnored @Dependency(TroveAPIModule.self) private var api
    @ObservationIgnored private let transport: Transport?
    private var owner: KeycloakSessionSnapshot?
    private var offers: [String: Components.Schemas.RevisionOffer] = [:]
    private var loading: [String: UUID] = [:]

    private var session: KeycloakSessionSnapshot? {
        if let transport {
            return transport.session()
        }
        return api.sessionSnapshot
    }

    init(transport: Transport? = nil) { self.transport = transport }

    func synchronizeSession() {
        guard owner != session else {
            return
        }
        owner = session
        offers = [:]
        loading = [:]
    }

    /// The offer read for exactly this enrollment state; an offer for an older state is not shown.
    func offer(for enrollment: Trove.Enrollment) -> Components.Schemas.RevisionOffer? {
        guard owner != nil, owner == session, let offer = offers[enrollment.id.lowercased()],
              offer.currentRevision == enrollment.currentRevision, offer.enrollmentStateVersion == enrollment.stateVersion else {
            return nil
        }
        return offer
    }

    func availability(for enrollment: Trove.Enrollment) -> Availability? {
        guard let offer = offer(for: enrollment), offer.reconsentRequired, let revision = offer.offeredRevision,
              revision > enrollment.currentRevision, let capabilities = offer.capabilities else {
            return nil
        }
        guard Self.clientCapabilities.definitionSchemaVersions.contains(capabilities.definitionSchemaVersion),
              Self.clientCapabilities.executionCapabilities.contains(capabilities.executionCapability) else {
            return .unsupported(revision: revision)
        }
        guard offer.eligibility == .eligible else {
            return .notEligible(revision: revision)
        }
        return selection(for: enrollment) == nil ? nil : .adoptable(revision: revision)
    }

    func selection(for enrollment: Trove.Enrollment) -> Selection? {
        guard let owner, let offer = offer(for: enrollment),
              offer.eligibility == .eligible, offer.reconsentRequired,
              let revision = offer.offeredRevision, revision > offer.currentRevision,
              let bundleSHA256 = offer.offeredBundleSha256, let studyID = UUID(uuidString: enrollment.studyId),
              (try? StudyBundleStore.Acknowledgment(studyID: studyID, revision: UInt(revision), bundleSHA256: bundleSHA256)) != nil,
              let requirements = offer.capabilities,
              Self.clientCapabilities.definitionSchemaVersions.contains(requirements.definitionSchemaVersion),
              Self.clientCapabilities.executionCapabilities.contains(requirements.executionCapability),
              offer.enrollmentStateVersion < Int64.max, !offer.enrollmentETag.isEmpty else {
            return nil
        }
        return Selection(
            session: owner,
            enrollmentID: enrollment.id,
            studyID: studyID,
            currentRevision: offer.currentRevision,
            revision: revision,
            bundleSHA256: bundleSHA256,
            stateVersion: offer.enrollmentStateVersion,
            stateTag: offer.enrollmentETag,
            requirements: requirements,
            clientCapabilities: Self.clientCapabilities
        )
    }

    /// Reads the offer for `enrollment`. When the server's state is newer, for example after an adoption whose response
    /// was lost, `reloadEnrollments` replaces the cached enrollment; the offer then applies to the reloaded state.
    func reconcile(_ enrollment: Trove.Enrollment, reloadEnrollments: () async -> Void) async {
        guard let server = await refresh(enrollmentID: enrollment.id) else {
            return
        }
        if server.revision != enrollment.currentRevision || server.stateVersion != enrollment.stateVersion {
            await reloadEnrollments()
        }
    }

    /// Reads the offer and returns the server's current revision and state version.
    @discardableResult
    func refresh(enrollmentID: String) async -> (revision: Int, stateVersion: Int64)? {
        synchronizeSession()
        guard let owner else {
            return nil
        }
        let key = enrollmentID.lowercased()
        let operation = UUID()
        loading[key] = operation
        do {
            let value: Components.Schemas.RevisionOffer
            if let transport {
                value = try await transport.load(owner, enrollmentID)
            } else {
                value = try await api.participantRevisionOffer(enrollmentID: enrollmentID, for: owner)
            }
            guard self.owner == owner, session == owner, loading[key] == operation else {
                return nil
            }
            loading[key] = nil
            guard !Task.isCancelled, value.enrollmentId.lowercased() == key,
                  value.currentRevision > 0, value.enrollmentStateVersion > 0 else {
                offers[key] = nil
                return nil
            }
            offers[key] = value
            return (value.currentRevision, value.enrollmentStateVersion)
        } catch {
            if self.owner == owner, loading[key] == operation {
                loading[key] = nil
                offers[key] = nil
            }
            return nil
        }
    }
}


extension TroveAPIModule {
    func participantRevisionOffer(enrollmentID: String, for session: KeycloakSessionSnapshot) async throws -> Components.Schemas.RevisionOffer {
        let offer = try await requireClient(for: session).getParticipantRevisionOffer(
            .init(path: .init(enrollmentId: enrollmentID))
        ).ok.body.json
        try validateSession(session)
        return offer
    }
}
