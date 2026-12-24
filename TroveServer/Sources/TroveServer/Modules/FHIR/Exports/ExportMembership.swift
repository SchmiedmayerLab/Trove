// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIServer


struct ExportMembership: Sendable {
    typealias Versions = Components.Schemas.StudyDataVersions
    struct Grant: Codable, Hashable, Sendable {
        let id: UUID
        let nodeID: UUID
        let enrollmentID: UUID
        let revision: Int

        init(_ grant: StudyDataFence.Grant) {
            id = grant.id
            nodeID = grant.nodeID
            enrollmentID = grant.enrollmentID
            revision = grant.revision
        }
    }

    struct Header: Codable, Sendable {
        struct SubjectOwner: Codable, Sendable {
            let enrollmentID: UUID
            let participantID: UUID
        }

        let studyID: UUID
        let id: UUID
        /// Private randomness for reproducible projected IDs.
        let projectionSeed: UUID
        let capturedAt: Date
        let versions: Versions
        let scope: ExportScope.Value
        // A nil value identifies an unrestricted capture. An explicit selection can be empty.
        var subjectOwners: [SubjectOwner]? // swiftlint:disable:this discouraged_optional_collection
    }

    let header: Header
    let outputs: [StudyDataQuery.Output]
    let grants: Set<Grant>
    let enrollmentEnds: [UUID: Date]
    let receiving: Set<UUID>
}


extension ExportMembership.Header {
    func manifest(outputCount: Int) -> Components.Schemas.FrozenExport {
        .init(
            id: id.uuidString,
            studyId: studyID.uuidString,
            versions: versions,
            capturedAt: capturedAt,
            scope: scope,
            status: .queued,
            preparation: .awaiting,
            outputCount: outputCount,
            projection: "study-results-v2",
            codebook: [
                "NDJSON files are partitioned by FHIR R4 resource type. Each line contains one resource.",
                "Publication files contain the protocol PlanDefinition, questionnaire ActivityDefinitions and the instrument graph.",
                "The archive also includes the original Questionnaire bytes for each exported instrument revision.",
                "A completed Grove Study Questionnaire Task links the accepted version of its QuestionnaireResponse.",
                "Task status is the state at capture: ready, completed, failed or cancelled.",
                "A ready Task whose window ended counts as missed at capture.",
                "A response authored or a failure recorded within the window can still be accepted until the study closes data collection.",
                "A failed Task was attempted in its session but could not be completed; lastModified is the failure time the device reported.",
                "The server can accept a failure only once its reported failure time has arrived.",
                "A completed Task's lastModified is when the server accepted the response, which can follow the window end.",
                "The server can accept a response only once its authored time has arrived.",
                "authoredOn is when the server recorded the assignment; lastModified is when the status last changed, and never before authoredOn.",
                "A performance window without an end has no deadline; such an occurrence is never missed.",
                "A cancelled Task with status reason excused was released by the study; lastModified is the excusal time.",
                "An excusal or revision adoption after the window ended leaves the Task missed if no earlier cancellation or outcome applies.",
                "Task files state the occurrence identity and its outcome as of the capture.",
                "A cancelled Task without a status reason stopped because of a study pause or revision adoption.",
                "A completed pause cancels unstarted tasks that fell due during the pause if their window had yet to end when the pause began.",
                "For these cancellations, lastModified is the effective pause start or revision adoption time, raised to authoredOn when earlier.",
                "The embedded manifest records the exact byte count and SHA-256 of each included file.",
                "Subject identifiers use the study enrollment namespace. Output versions identify exact source nodes within this study.",
                "Clinical membership rows refer to the selected FHIR resources by resource type and ID.",
                "Publication revisions identify the consent-backed grants and the task revisions. isCurrent describes the instant of capture."
            ],
            exclusions: [
                "Withdrawn enrollments, their tasks and retracted records are ineligible.",
                "Recording bytes require their separate authorized download.",
                "Device unit identifiers follow the study publication disclosure policy.",
                "Original authoring files, responses still being answered and provider coverage are excluded.",
                "A QuestionnaireResponse omits the submitted author and source; the receipt supplies its identity, subject and version."
            ]
        )
    }
}
