//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import GroveVapor
import OpenAPIRuntime
import OpenAPIVapor
import TroveAPIServer
import Vapor


struct Controller: APIProtocol {
    private var grove: GroveVapor
    let browserDownloads: StudyExportBrowserDownloads
    let inferenceConnections: InferenceConnectionHTTPRuntime?
    let sourceRevision: SourceRevision?

    init(
        grove: GroveVapor,
        browserDownloads: StudyExportBrowserDownloads,
        inferenceConnections: InferenceConnectionHTTPRuntime? = nil,
        sourceRevision: SourceRevision? = nil
    ) {
        self.grove = grove
        self.browserDownloads = browserDownloads
        self.inferenceConnections = inferenceConnections
        self.sourceRevision = sourceRevision
    }
}


// MARK: - Services

extension Controller {
    var accountAttributeSettings: AccountAttributeSettings {
        grove[AccountAttributeSettings.self]
    }

    var nativeReconciliationSettings: NativeReconciliationSettings {
        grove[NativeReconciliationSettings.self]
    }

    var providerRuntime: ProviderRuntime {
        grove[ProviderRuntime.self]
    }

    var delegationService: DelegationService {
        grove[DelegationService.self]
    }

    var studyService: StudyService {
        grove[StudyService.self]
    }

    var studyValidationService: StudyValidationService {
        grove[StudyValidationService.self]
    }

    var componentService: ComponentService {
        grove[ComponentService.self]
    }

    var componentScheduleService: ComponentScheduleService {
        grove[ComponentScheduleService.self]
    }

    var groupService: GroupService {
        grove[GroupService.self]
    }

    var studyBundleService: StudyBundleService {
        grove[StudyBundleService.self]
    }

    var profileService: ProfileService {
        grove[ProfileService.self]
    }

    var sourceBindingService: SourceBindingService {
        grove[SourceBindingService.self]
    }

    var sourceInstallationService: SourceInstallationService {
        grove[SourceInstallationService.self]
    }

    var recordingTransferService: RecordingTransferService {
        grove[RecordingTransferService.self]
    }

    var clinicalEventService: ClinicalEventService {
        grove[ClinicalEventService.self]
    }

    var invitationCodeService: InvitationCodeService {
        grove[InvitationCodeService.self]
    }

    var publishedStudyService: PublishedStudyService {
        grove[PublishedStudyService.self]
    }

    var enrollmentService: EnrollmentService {
        grove[EnrollmentService.self]
    }

    var participantEnrollmentService: ParticipantEnrollmentService {
        grove[ParticipantEnrollmentService.self]
    }

    var consentService: ConsentService {
        grove[ConsentService.self]
    }

    var objectStorageService: ObjectStorageService {
        grove[ObjectStorageService.self]
    }

    var authorizationService: AuthorizationService {
        grove[AuthorizationService.self]
    }

    var refreshNotificationService: RefreshNotificationService {
        grove[RefreshNotificationService.self]
    }
}
