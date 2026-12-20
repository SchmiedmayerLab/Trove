//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// Identifiers from verified server context, never a request's asserted identity.
struct AuditActor: Sendable, Equatable {
    let issuer: String
    let subject: String
}


struct AuditReceipt: Sendable {
    let id: UUID
    let occurredAt: Date
}


enum AuditError: Error, Equatable {
    case transactionRequired
    case disclosureInsideTransaction
    case unsupportedDatabase
    case invalidAction
    case invalidMetadata
    case invalidScope
}


/// Deliberately has no arbitrary metadata, error message, token, or payload field.
struct AuditEvent: Sendable {
    enum Action: String, Codable, CaseIterable, Sendable {
        case consentRecorded = "consent.recorded"
        case taskSessionStarted = "task.session.started"
        case taskCompletionAccepted = "task.completion.accepted"
        case taskReceiptDisclosure = "task.receipt.disclosure"
        case taskSessionDisclosure = "task.session.disclosure"
        case taskExcused = "task.excused"
        case taskFailed = "task.failed"
        case studyLifecycleChanged = "study.lifecycle.changed"
        case studyDataRefused = "study.data.refused"
        case consentPDFDisclosure = "consent.pdf.disclosure"
        case consentRecordsDisclosure = "consent.records.disclosure"
        case tasksAssigned = "tasks.assigned"
        case tasksInvalidated = "tasks.invalidated"
        case tasksDisclosure = "tasks.disclosure"
        case collectionPlanDisclosure = "collection.plan.disclosure"
        case collectionReconciliationIssued = "collection.reconciliation.issued"
        case collectionReconciliationCompleted = "collection.reconciliation.completed"
        case enrollmentWithdrawn = "enrollment.withdrawn"
        case invitationCodeDeleted = "study.invitation-code.deleted"
        case invitationCodeRedeemed = "study.invitation-code.redeemed"
        case studyPublished = "study.published"
        case studyPublicationDisclosure = "study.publication.disclosure"
        case studyDraftDeleted = "study.draft.deleted"
        case studyDraftCreated = "study.draft.created"
        case studyDraftEdited = "study.draft.edited"
        case studyDraftValidated = "study.draft.validated"
        case studyDraftDisclosure = "study.draft.disclosure"
        case authoringJobCreated = "authoring.job.created"
        case authoringJobExtraction = "authoring.job.extraction"
        case authoringJobCandidate = "authoring.job.candidate"
        case authoringJobApplied = "authoring.job.applied"
        case authoringJobCompleted = "authoring.job.completed"
        case authoringJobCancelled = "authoring.job.cancelled"
        case authoringJobDisclosure = "authoring.job.disclosure"
        case studyLanguageApproved = "study.language.approved"
        case studyLanguageApprovalRevoked = "study.language.approval.revoked"
        case delegationCreated = "delegation.created"
        case delegationRevoked = "delegation.revoked"
        case delegationDisclosure = "delegation.disclosure"
        case studyBundleDisclosure = "study.bundle.disclosure"
        case artifactDiscardScheduled = "artifact.discard.scheduled"
        case browserExportSessionClosed = "export.browser.session.closed"
        case artifactCleanupDispatchReconciled = "artifact.cleanup.dispatch.reconciled"
        case recordingTransferDeclared = "recording.transfer.declared"
        case recordingTransferStored = "recording.transfer.stored"
        case recordingTransferReceiptDisclosure = "recording.transfer.receipt.disclosure"
        case recordingArtifactDiscardScheduled = "recording.artifact.discard.scheduled"
        case sourceRegistered = "source.registered"
        case sourceRevoked = "source.revoked"
        case sourceInstallationRegistered = "source.installation.registered"
        case sourceInstallationRevoked = "source.installation.revoked"
        case sourceIdentityDisclosure = "source.identity.disclosure"
        case accountAttributeObserved = "account.attribute.observed"
        case accountAttributeDisclosed = "account.attribute.disclosed"
        case clinicalEventAccepted = "clinical.event.accepted"
        case clinicalEventAttributed = "clinical.event.attributed"
        case clinicalRetractionReversed = "clinical.retraction.reversed"
        case clinicalEventReceiptDisclosure = "clinical.event.receipt.disclosure"
        case exportCreated = "study.export.created"
        case exportPreparationRequested = "study.export.preparation.requested"
        case exportExecuted = "study.export.executed"
        case exportDisclosure = "study.export.disclosure"
        case studyDataGranted = "study.data.granted"
        case studyAuditDisclosure = "study.audit.disclosure"
        case studyDataDisclosure = "study.data.disclosure"
        case studyRecordingDisclosure = "study.recording.disclosure"
        case studyOmissionsDisclosure = "study.omissions.disclosure"
        case studyEnrollmentsDisclosure = "study.enrollments.disclosure"
        case collectionOmissionAccepted = "collection.omission.accepted"
        case inferenceConnectionCheckIntent = "inference.connection.check.intent"
        case inferenceConnectionCreated = "inference.connection.created"
        case inferenceConnectionDisabled = "inference.connection.disabled"
        case inferencePolicyApproved = "inference.policy.approved"
        case inferencePolicyRevoked = "inference.policy.revoked"
        case inferencePlatformDefaultChanged = "inference.platform.default.changed"
        case inferenceDefaultEligibilityChanged = "inference.platform.default.eligibility.changed"
        case inferenceCredentialSelectionChanged = "inference.credential.selection.changed"
        case inferenceCredentialActivated = "inference.credential.activated"
        case integrationCredentialCreated = "integration.credential.created"
        case integrationCredentialRevoked = "integration.credential.revoked"
        case integrationCredentialActivated = "integration.credential.activated"
        case platformIntegrationCredentialCreated = "integration.platform.credential.created"
        case platformIntegrationCredentialRevoked = "integration.platform.credential.revoked"
        case platformIntegrationCredentialActivated = "integration.platform.credential.activated"
        case integrationCredentialAssigned = "integration.credential.assigned"
        case integrationCredentialAssignmentRevoked = "integration.credential.assignment.revoked"
        case providerRegistrationDisclosure = "provider.registration.disclosure"
        case providerRegistrationChanged = "provider.registration.changed"
        case providerLinkStarted = "provider.link.started"
        case providerLinkDispatched = "provider.link.dispatched"
        case providerLinkCompleted = "provider.link.completed"
        case providerConnectionDisconnected = "provider.connection.disconnected"
        case providerRefreshDispatched = "provider.refresh.dispatched"
        case providerCredentialRotated = "provider.credential.rotated"
        case providerCredentialUncertain = "provider.credential.uncertain"
        case providerCredentialRetired = "provider.credential.retired"
        case providerFetchDispatched = "provider.fetch.dispatched"
        case providerPageStaged = "provider.page.staged"
        case providerPageAccepted = "provider.page.accepted"
        case providerStatusDisclosure = "provider.status.disclosure"
        case teamCreated = "team.created"
        case teamSettingsChanged = "team.settings.changed"
        case teamMemberAdded = "team.member.added"
        case teamMemberRoleChanged = "team.member.role.changed"
        case teamMemberRemoved = "team.member.removed"
        case teamInvitationCreated = "team.invitation.created"
        case teamInvitationRevoked = "team.invitation.revoked"
        case teamInvitationAccepted = "team.invitation.accepted"
        case teamInitialRecorded = "team.initial.recorded"
        case teamDirectorySearched = "team.directory.searched"
        case studyAccessGranted = "study.access.granted"
        case studyAccessRevoked = "study.access.revoked"

        var scopeKind: Scope.Kind {
            switch self {
            case .authoringJobCreated, .authoringJobExtraction, .authoringJobCompleted,
                 .authoringJobCandidate, .authoringJobApplied, .authoringJobCancelled, .authoringJobDisclosure: .study
            case .inferenceConnectionCheckIntent, .inferenceConnectionCreated, .inferenceConnectionDisabled, .inferencePolicyApproved,
                 .inferencePolicyRevoked, .inferenceCredentialActivated, .inferenceCredentialSelectionChanged: .group
            case .integrationCredentialCreated, .integrationCredentialRevoked, .integrationCredentialActivated: .group
            case .teamCreated, .teamSettingsChanged, .teamMemberAdded, .teamMemberRoleChanged, .teamMemberRemoved,
                 .teamInvitationCreated, .teamInvitationRevoked, .teamInvitationAccepted, .teamInitialRecorded,
                 .teamDirectorySearched: .group
            case .inferencePlatformDefaultChanged, .inferenceDefaultEligibilityChanged,
                 .platformIntegrationCredentialCreated, .platformIntegrationCredentialRevoked, .platformIntegrationCredentialActivated,
                 .integrationCredentialAssigned, .integrationCredentialAssignmentRevoked, .artifactCleanupDispatchReconciled,
                 .browserExportSessionClosed: .platform
            case .providerRegistrationChanged: .providerRegistration
            case .providerRegistrationDisclosure, .providerLinkStarted, .providerLinkDispatched, .providerLinkCompleted,
                 .providerConnectionDisconnected, .providerRefreshDispatched, .providerCredentialRotated,
                 .providerCredentialUncertain, .providerCredentialRetired, .providerFetchDispatched, .providerPageStaged, .providerPageAccepted,
                 .providerStatusDisclosure: .participantProvider
            case .recordingTransferDeclared, .recordingTransferStored, .recordingTransferReceiptDisclosure, .recordingArtifactDiscardScheduled,
                 .sourceRegistered, .sourceRevoked, .sourceInstallationRegistered, .sourceInstallationRevoked,
                 .sourceIdentityDisclosure,
                 .clinicalEventAccepted, .clinicalEventAttributed, .clinicalRetractionReversed, .clinicalEventReceiptDisclosure,
                 .collectionOmissionAccepted, .accountAttributeObserved:
                .participantSource
            case .tasksAssigned, .tasksInvalidated, .tasksDisclosure,
                 .taskSessionStarted, .taskCompletionAccepted, .taskReceiptDisclosure, .taskSessionDisclosure, .taskExcused, .taskFailed,
                 .studyLifecycleChanged, .studyDataRefused,
                 .consentRecorded, .consentPDFDisclosure, .consentRecordsDisclosure, .collectionPlanDisclosure, .enrollmentWithdrawn,
                 .collectionReconciliationIssued, .collectionReconciliationCompleted,
                 .studyPublished, .studyPublicationDisclosure, .studyDraftDeleted, .studyBundleDisclosure, .artifactDiscardScheduled,
                 .exportCreated, .exportPreparationRequested, .exportExecuted, .exportDisclosure,
                 .studyDataGranted, .studyAuditDisclosure, .studyDataDisclosure, .studyRecordingDisclosure, .studyOmissionsDisclosure,
                 .studyEnrollmentsDisclosure, .studyDraftCreated, .studyDraftEdited, .studyDraftValidated,
                 .studyDraftDisclosure, .delegationCreated, .delegationRevoked, .delegationDisclosure,
                 .studyLanguageApproved, .studyLanguageApprovalRevoked, .accountAttributeDisclosed,
                 .studyAccessGranted, .studyAccessRevoked, .invitationCodeDeleted, .invitationCodeRedeemed: .study
            }
        }

        var isDisclosure: Bool {
            switch self {
            case .browserExportSessionClosed: false
            case .authoringJobDisclosure: true
            case .authoringJobCreated, .authoringJobExtraction, .authoringJobCompleted,
                 .authoringJobCandidate, .authoringJobApplied, .authoringJobCancelled: false
            case .inferenceConnectionCheckIntent, .inferenceConnectionCreated, .inferenceConnectionDisabled, .inferencePolicyApproved,
                 .inferencePolicyRevoked, .inferenceCredentialActivated, .inferenceCredentialSelectionChanged: false
            case .inferencePlatformDefaultChanged, .inferenceDefaultEligibilityChanged,
                 .integrationCredentialCreated, .integrationCredentialRevoked, .integrationCredentialActivated,
                 .platformIntegrationCredentialCreated, .platformIntegrationCredentialRevoked, .platformIntegrationCredentialActivated,
                 .integrationCredentialAssigned, .integrationCredentialAssignmentRevoked, .artifactCleanupDispatchReconciled: false
            case .teamCreated, .teamSettingsChanged, .teamMemberAdded, .teamMemberRoleChanged, .teamMemberRemoved,
                 .teamInvitationCreated, .teamInvitationRevoked, .teamInvitationAccepted, .teamInitialRecorded,
                 .teamDirectorySearched, .studyAccessGranted, .studyAccessRevoked: false
            case .providerStatusDisclosure, .providerRegistrationDisclosure: true
            case .providerRegistrationChanged, .providerLinkStarted, .providerLinkDispatched, .providerLinkCompleted, .providerConnectionDisconnected,
                 .providerRefreshDispatched, .providerCredentialRotated, .providerCredentialUncertain, .providerCredentialRetired,
                 .providerFetchDispatched, .providerPageStaged, .providerPageAccepted: false
            case .tasksDisclosure, .taskReceiptDisclosure, .taskSessionDisclosure,
                 .recordingTransferReceiptDisclosure, .consentPDFDisclosure, .consentRecordsDisclosure,
                 .collectionPlanDisclosure, .studyBundleDisclosure,
                 .exportDisclosure, .clinicalEventReceiptDisclosure, .studyAuditDisclosure, .studyDataDisclosure, .studyRecordingDisclosure,
                 .studyDraftDisclosure,
                 .studyOmissionsDisclosure, .studyEnrollmentsDisclosure, .accountAttributeDisclosed,
                 .delegationDisclosure, .studyPublicationDisclosure, .sourceIdentityDisclosure: true
            case .tasksAssigned, .tasksInvalidated, .taskSessionStarted, .taskCompletionAccepted, .taskExcused, .taskFailed,
                 .studyLifecycleChanged, .studyDataRefused,
                 .consentRecorded, .enrollmentWithdrawn, .studyPublished, .studyDraftDeleted, .artifactDiscardScheduled,
                 .collectionReconciliationIssued, .collectionReconciliationCompleted,
                 .recordingTransferDeclared, .recordingTransferStored, .recordingArtifactDiscardScheduled,
                 .sourceRegistered, .sourceRevoked, .sourceInstallationRegistered, .sourceInstallationRevoked,
                 .clinicalEventAccepted, .clinicalEventAttributed, .clinicalRetractionReversed,
                 .exportCreated, .exportPreparationRequested, .exportExecuted, .studyDataGranted,
                 .collectionOmissionAccepted, .studyDraftCreated, .studyDraftEdited, .studyDraftValidated, .delegationCreated, .delegationRevoked,
                 .studyLanguageApproved, .studyLanguageApprovalRevoked, .accountAttributeObserved,
                 .invitationCodeDeleted, .invitationCodeRedeemed: false
            }
        }
    }

    struct Context: Sendable {
        let actor: AuditActor
        var initiator: AuditActor?
        var executingClientID: String?
        var delegationID: UUID?
        var correlationID = UUID()
        /// Actual deployment revision when available; absence is not fabricated evidence.
        var applicationRevision: String?
    }

    enum Scope: Sendable {
        case study(studyID: UUID, groupID: UUID? = nil)
        case group(groupID: UUID)
        case platform
        case participantSource(participantID: UUID, sourceBindingID: UUID)
        case providerRegistration(registrationID: UUID)
        case participantProvider(participantID: UUID, registrationID: UUID)

        enum Kind: String, Sendable {
            case study
            case group
            case platform
            case participantSource = "participant_source"
            case providerRegistration = "provider_registration"
            case participantProvider = "participant_provider"
        }

        var kind: Kind {
            switch self {
            case .study: .study
            case .group: .group
            case .platform: .platform
            case .participantSource: .participantSource
            case .providerRegistration: .providerRegistration
            case .participantProvider: .participantProvider
            }
        }
    }

    struct Target: Sendable {
        let id: UUID
        var version: String?
    }

    let id = UUID()
    let occurredAt = Date()
    let context: Context
    let action: Action
    let scope: Scope
    let target: Target
}


extension AuditEvent {
    func validate() throws {
        guard action.scopeKind == scope.kind else {
            throw AuditError.invalidScope
        }
        let targetVersionLimit = switch action {
        case .inferenceCredentialSelectionChanged: 700
        case .inferencePlatformDefaultChanged: 242
        case .sourceRevoked, .sourceInstallationRevoked: 200
        // The previous and new name and icon of a team as JSON: two names of 100 scalars, escaped, and two icons.
        case .teamSettingsChanged: 2048
        default: 128
        }
        let actors = [context.actor] + (context.initiator.map { [$0] } ?? [])
        guard actors.allSatisfy({ !$0.issuer.isEmpty && $0.issuer.utf8.count <= 2048
            && !$0.subject.isEmpty && $0.subject.utf8.count <= 255 }),
            target.version.map({ !$0.isEmpty && $0.utf8.count <= targetVersionLimit }) ?? true,
            context.applicationRevision.map({ !$0.isEmpty && $0.utf8.count <= 128 }) ?? true,
            context.executingClientID.map({ !$0.isEmpty && $0.utf8.count <= 255 }) ?? true,
            context.delegationID == nil || (context.initiator != nil && context.executingClientID != nil) else {
            throw AuditError.invalidMetadata
        }
    }
}
