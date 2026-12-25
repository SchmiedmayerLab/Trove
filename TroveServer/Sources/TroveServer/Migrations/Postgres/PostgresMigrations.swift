//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Vapor


/// Creates the current schema in a fresh primary database (`.psql`).
/// Development schema changes require recreating the database, not upgrading old rows.
func configurePostgresMigrations(for app: Application, taskObservationFinalization: Bool) {
    app.migrations.add(CreateDatabaseGeneration())
    app.migrations.add(CreateGroups())
    // Team memberships and invitations, the people recorded at sign-in, and study grants to members.
    app.migrations.add(CreateTeamMemberships())
    app.migrations.add(CreateResearcherIdentities())
    app.migrations.add(CreateStudy())
    app.migrations.add(CreateStudyGrants())
    app.migrations.add(CreateStudyDelegations())
    app.migrations.add(CreateAuthoringJobs())
    app.migrations.add(CreateComponents())
    app.migrations.add(CreateComponentSchedules())
    app.migrations.add(CreateStoredArtifacts())
    app.migrations.add(CreatePublishedStudies())
    app.migrations.add(CreateStudyPublicationCandidates())
    app.migrations.add(CreateParticipants())
    app.migrations.add(CreateNotificationDevices())
    app.migrations.add(CreateProviderRegistrations())
    app.migrations.add(CreateSourceBindings())
    app.migrations.add(CreateSourceIdentityKeys())
    app.migrations.add(CreateSourceInstallations())
    app.migrations.add(CreateInvitationCodes())
    app.migrations.add(CreateEnrollments())
    app.migrations.add(CreateEnrollmentConsents())
    app.migrations.add(CreateAccountAttributeObservations())
    app.migrations.add(CreateNativeReconciliations())
    app.migrations.add(CreateAuditEvents())
    app.migrations.add(CreateIntegrationCredentials())
    app.migrations.add(CreateInferenceConnections())
    app.migrations.add(CreateInferenceCredentialCommands())
    app.migrations.add(CreateClinicalEvents())
    app.migrations.add(CreateRecordingTransfers())
    app.migrations.add(CreateProviderConnections())
    // Readiness facts, administration languages, publication evidence and language approvals.
    app.migrations.add(AddPublicationReadiness())
    app.migrations.add(CreateQuestionnaireLanguageApprovals())
    app.migrations.add(CreateInferencePlatformDefault())
    app.migrations.add(CreateInferenceDefaultEligibility())
    app.migrations.add(CreateHostedAuthoringAttempts())
    // Task occurrences, their synchronization cursors and the published task plan.
    app.migrations.add(CreateTaskOccurrences())
    // Task sessions, accepted completions, failures and excusals.
    app.migrations.add(CreateTaskCompletions())
    app.migrations.add(ProtectTaskHistory())
    app.migrations.add(CreateTaskObservationDerivations())
    app.migrations.add(CreateCollectionOmissions())
    // Study lifecycle state and its transition history.
    app.migrations.add(CreateStudyLifecycles())
    // Frozen study export jobs and their written files.
    app.migrations.add(CreateStudyExports())
    app.migrations.add(CreateStudyExportBrowserDownloads())
    if taskObservationFinalization {
        app.migrations.add(CreateTaskObservationFinalization())
    }
}
