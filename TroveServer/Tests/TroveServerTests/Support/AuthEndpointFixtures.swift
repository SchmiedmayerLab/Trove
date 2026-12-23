//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveHealthKit
import GroveLocalization
import JWTKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


let dummyUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
let dummyRevision = "99999"
let dummyTask = String(repeating: "a", count: 64)

struct FixtureIDs: Sendable {
    static let dummy = FixtureIDs(
        groupId: dummyUUID,
        studyId: dummyUUID,
        healthDataId: dummyUUID,
        informationalId: dummyUUID,
        questionnaireId: dummyUUID,
        scheduleId: dummyUUID,
        draftRevision: dummyUUID,
        validationID: dummyUUID
    )

    let groupId: UUID
    let studyId: UUID
    let healthDataId: UUID
    let informationalId: UUID
    let questionnaireId: UUID
    let scheduleId: UUID
    let draftRevision: UUID
    let validationID: UUID
}

// MARK: - Static Helpers

extension AuthIntegrationTests {
    static let validatorIdentity = QuestionnaireWorkerReply.identity

    static var validator: FHIRValidationClient {
        QuestionnaireWorkerReply.validator()
    }

    static var authority: GrantorAuthorityProvider {
        .init { actor in
            .init(
                issuer: actor.issuer,
                subject: actor.subject,
                enabled: true,
                roles: []
            )
        }
    }

    static func researcher(
        _ method: HTTPMethod,
        _ path: String,
        body: Data? = nil,
        draftRevision: UUID? = nil,
        minRole: AuthContext.GroupRole = .researcher, // swiftlint:disable:this function_default_parameter_at_end
        successStatus: HTTPStatus,
        requiresGroupAccess: Bool = true
    ) -> AuthEndpoint {
        AuthEndpoint(
            method: method,
            path: path,
            body: body,
            contentType: body != nil ? .json : nil,
            role: .researcher(minRole: minRole, requiresGroupAccess: requiresGroupAccess),
            successStatus: successStatus,
            ifMatch: draftRevision.map { "\"\($0)\"" }
        )
    }

    static func exporter(_ method: HTTPMethod, _ path: String, successStatus: HTTPStatus, body: Data? = nil) -> AuthEndpoint {
        AuthEndpoint(
            method: method, path: path, body: body, contentType: body != nil ? .json : nil, role: .exporter, successStatus: successStatus
        )
    }

    static func participant(
        _ method: HTTPMethod,
        _ path: String,
        successStatus: HTTPStatus,
        body: Data? = nil,
        contentType: HTTPMediaType? = nil
    ) -> AuthEndpoint {
        AuthEndpoint(
            method: method,
            path: path,
            body: body,
            contentType: contentType ?? (body != nil ? .json : nil),
            role: .participant,
            successStatus: successStatus
        )
    }

    /// The study-editor or principal-investigator grant, or the administrator role in the study's team.
    static func editor(
        _ method: HTTPMethod,
        _ path: String,
        body: Data? = nil,
        draftRevision: UUID? = nil, // swiftlint:disable:this function_default_parameter_at_end
        successStatus: HTTPStatus
    ) -> AuthEndpoint {
        var endpoint = researcher(method, path, body: body, draftRevision: draftRevision, successStatus: successStatus)
        endpoint.role = .studyEditor
        return endpoint
    }

    private static func dataRead(_ path: String, success: HTTPStatus = .ok) -> AuthEndpoint {
        AuthEndpoint(method: .GET, path: path, body: nil, contentType: nil, role: .dataReader, successStatus: success)
    }

    // swiftlint:disable:next function_body_length
    static func allEndpoints(_ ids: FixtureIDs) -> [AuthEndpoint] {
        let groupId = ids.groupId
        let studyId = ids.studyId
        let healthDataId = ids.healthDataId
        let informationalId = ids.informationalId
        let questionnaireId = ids.questionnaireId
        let scheduleId = ids.scheduleId
        let informational = jsonData(Components.Schemas.InformationalComponentInput(
            name: "X",
            data: .init([.enUS: InformationalContent(title: "T", content: "C")])
        ))
        let questionnaire = jsonData(Components.Schemas.QuestionnaireComponentInput(
            name: "X",
            data: QuestionnaireContent(questionnaire: "{}")
        ))
        let healthData = jsonData(Components.Schemas.HealthDataComponentInput(
            name: "X",
            data: .init(sampleTypes: [.quantity(.heartRate)], historicalDataCollection: .init())
        ))
        let scheduleBody = jsonData(scheduleBody())
        let dummyId = dummyUUID
        let base = apiBasePath

        return [
            AuthEndpoint(
                method: .GET, path: "\(base)/collection-capabilities", body: nil, contentType: nil, role: .authenticated, successStatus: .ok
            ),
            // Groups
            researcher(.GET, "\(base)/groups", successStatus: .ok, requiresGroupAccess: false),
            researcher(.GET, "\(base)/groups/\(groupId)", successStatus: .ok),
            // Studies
            researcher(.GET, "\(base)/studies/\(studyId)", successStatus: .ok),
            researcher(.GET, "\(base)/groups/\(groupId)/studies", successStatus: .ok),
            editor(.PATCH, "\(base)/studies/\(studyId)", body: jsonData(patchBody()), draftRevision: ids.draftRevision, successStatus: .ok),
            researcher(.POST, "\(base)/groups/\(groupId)/studies", body: jsonData(studyBody()), minRole: .admin, successStatus: .created),
            researcher(.GET, "\(base)/studies/\(studyId)/collection-provider-capabilities", successStatus: .ok),
            // Invitation Codes
            editor(.GET, "\(base)/studies/\(studyId)/invitation-codes", successStatus: .ok),
            editor(.POST, "\(base)/studies/\(studyId)/invitation-codes", body: jsonData(["count": 1] as [String: Any]), successStatus: .created),
            editor(.DELETE, "\(base)/studies/\(studyId)/invitation-codes/\(dummyId)", successStatus: .notFound),
            // Published Studies & Enrollments
            editor(
                .POST,
                "\(base)/studies/\(studyId)/publish",
                body: jsonData(Components.Schemas.StudyPublicationInput(validationId: ids.validationID.uuidString)),
                draftRevision: ids.draftRevision,
                successStatus: .created
            ),
            editor(.POST, "\(base)/studies/\(studyId)/draft/validations", draftRevision: ids.draftRevision, successStatus: .created),
            // The synthetic digest names no stored resource.
            editor(
                .POST,
                "\(base)/studies/\(studyId)/components/\(questionnaireId)/language-approvals",
                body: jsonData(Components.Schemas.QuestionnaireLanguageApprovalInput(sha256: String(repeating: "0", count: 64), language: "en-US")),
                successStatus: .conflict
            ),
            editor(.POST, "\(base)/studies/\(studyId)/components/\(questionnaireId)/language-approvals/\(dummyId)/revoke", successStatus: .notFound),
            researcher(.GET, "\(base)/studies/\(studyId)/delegations", successStatus: .ok),
            editor(
                .POST,
                "\(base)/studies/\(studyId)/delegations",
                body: jsonData(Components.Schemas.StudyDelegationInput(
                    clientId: "trove-draft-editor", preset: .editStudyDraft, expiresAt: Date().addingTimeInterval(3600)
                )),
                successStatus: .created
            ),
            researcher(.POST, "\(base)/studies/\(studyId)/delegations/\(dummyId)/revoke", successStatus: .forbidden),
            researcher(.GET, "\(base)/studies/\(studyId)/published", successStatus: .ok),
            researcher(.GET, "\(base)/studies/\(studyId)/lifecycle-transitions", successStatus: .ok),
            editor(
                .POST,
                "\(base)/studies/\(studyId)/lifecycle-transitions",
                body: jsonData(Components.Schemas.StudyLifecycleTransitionInput(command: .pause, reason: "Synthetic protocol pause")),
                successStatus: .created
            )
                .with(ifMatch: StudyLifecycleTag.make(studyID: studyId, version: 1)),
            AuthEndpoint(
                method: .GET,
                path: "\(base)/studies/\(studyId)/audit-events",
                body: nil,
                contentType: nil,
                role: .auditReader,
                successStatus: .ok
            ),
            dataRead("\(base)/studies/\(studyId)/enrollments"),
            dataRead(
                "\(base)/studies/\(studyId)/enrollments/\(dummyId)/account-attributes/bloodType", success: .notFound
            ),
            dataRead("\(base)/studies/\(studyId)/data"),
            dataRead("\(base)/studies/\(studyId)/data/omissions"),
            AuthEndpoint(
                method: .POST,
                path: "\(base)/studies/\(studyId)/tasks/\(dummyTask)/excusal",
                body: nil,
                contentType: nil,
                role: .taskExcusal,
                successStatus: .notFound,
                ifMatch: "\"1\""
            ),
            dataRead("\(base)/studies/\(studyId)/tasks"),
            dataRead("\(base)/studies/\(studyId)/participants"),
            exporter(
                .POST, "\(base)/studies/\(studyId)/exports", successStatus: .ok, body: jsonData(["requestId": UUID().uuidString, "versions": "current"])
            ),
            exporter(.GET, "\(base)/studies/\(studyId)/exports/\(dummyId)", successStatus: .notFound),
            exporter(.POST, "\(base)/studies/\(studyId)/exports/\(dummyId)/execution", successStatus: .notFound),
            exporter(.POST, "\(base)/studies/\(studyId)/exports/\(dummyId)/execution?background=false", successStatus: .notFound),
            AuthEndpoint(
                method: .POST, path: "\(base)/exports/browser-downloads/close-session", body: nil, contentType: nil, role: .authenticated, successStatus: .noContent
            ),
            exporter(.GET, "\(base)/studies/\(studyId)/exports/\(dummyId)/records", successStatus: .notFound),
            exporter(.GET, "\(base)/studies/\(studyId)/exports/\(dummyId)/download", successStatus: .notFound),
            exporter(.GET, "\(base)/studies/\(studyId)/data/recordings/\(dummyId)", successStatus: .notFound),

            // The positive administrator fixture has an accepted publication.
            researcher(.DELETE, "\(base)/studies/\(studyId)", draftRevision: ids.draftRevision, minRole: .admin, successStatus: .conflict),

            // Components
            researcher(.GET, "\(base)/studies/\(studyId)/components", successStatus: .ok),
            researcher(.GET, "\(base)/studies/\(studyId)/components/informational/\(informationalId)", successStatus: .ok),
            researcher(.GET, "\(base)/studies/\(studyId)/components/questionnaire/\(questionnaireId)", successStatus: .ok),
            researcher(.GET, "\(base)/studies/\(studyId)/components/health-data/\(healthDataId)", successStatus: .ok),
            editor(.POST, "\(base)/studies/\(studyId)/components/informational", body: informational, draftRevision: ids.draftRevision, successStatus: .created),
            editor(.POST, "\(base)/studies/\(studyId)/components/questionnaire", body: questionnaire, draftRevision: ids.draftRevision, successStatus: .created),
            editor(.POST, "\(base)/studies/\(studyId)/components/health-data", body: healthData, draftRevision: ids.draftRevision, successStatus: .created),
            editor(.PUT, "\(base)/studies/\(studyId)/components/informational/\(informationalId)", body: informational, draftRevision: ids.draftRevision, successStatus: .ok),
            editor(.PUT, "\(base)/studies/\(studyId)/components/questionnaire/\(questionnaireId)", body: questionnaire, draftRevision: ids.draftRevision, successStatus: .ok),
            editor(.PUT, "\(base)/studies/\(studyId)/components/health-data/\(healthDataId)", body: healthData, draftRevision: ids.draftRevision, successStatus: .ok),
            // Component Schedules (use questionnaire — health-data doesn't support schedules)
            editor(.POST, "\(base)/studies/\(studyId)/components/\(questionnaireId)/validations", successStatus: .ok),
            researcher(
                .POST,
                "\(base)/studies/\(studyId)/components/\(questionnaireId)/scenarios",
                body: jsonData(Components.Schemas.QuestionnaireScenarioInput(scenarios: [.init(name: "Unanswered", item: [])])),
                successStatus: .ok
            ),
            researcher(
                .POST,
                "\(base)/studies/\(studyId)/components/\(questionnaireId)/observation-preview",
                body: jsonData(Components.Schemas.QuestionnaireObservationPreviewInput(item: [])),
                draftRevision: ids.draftRevision,
                successStatus: .ok
            ),
            researcher(.GET, "\(base)/studies/\(studyId)/components/\(questionnaireId)/schedules", successStatus: .ok),
            editor(.POST, "\(base)/studies/\(studyId)/components/\(questionnaireId)/schedules", body: scheduleBody, draftRevision: ids.draftRevision, successStatus: .created),
            researcher(.GET, "\(base)/studies/\(studyId)/components/\(questionnaireId)/schedules/\(scheduleId)", successStatus: .ok),
            editor(.PUT, "\(base)/studies/\(studyId)/components/\(questionnaireId)/schedules/\(scheduleId)", body: scheduleBody, draftRevision: ids.draftRevision, successStatus: .ok),
            editor(.DELETE, "\(base)/studies/\(studyId)/components/\(questionnaireId)/schedules/\(scheduleId)", draftRevision: ids.draftRevision, successStatus: .noContent),
            // Components — destructive (after schedules, which depend on the component existing)
            editor(.DELETE, "\(base)/studies/\(studyId)/components/\(healthDataId)", draftRevision: ids.draftRevision, successStatus: .noContent),

            // Participant — profile & studies (fixture pre-created by participantAllowedActions)
            participant(.POST, "\(base)/participant/profile", successStatus: .conflict, body: jsonData(profileBody())),
            participant(.GET, "\(base)/participant/profile", successStatus: .ok),
            participant(.PUT, "\(base)/participant/profile", successStatus: .ok, body: jsonData(profileBody(firstName: "Updated"))),
            participant(.POST, "\(base)/participant/sources", successStatus: .ok, body: jsonData([
                "registrationID": dummyId.uuidString, "repositoryKind": "healthkit",
                "credentialBase64": Data(repeating: 0x41, count: 32).base64EncodedString()
            ])),
            participant(.GET, "\(base)/participant/source-installations/\(dummyId)", successStatus: .ok),
            participant(.POST, "\(base)/participant/source-installations/\(dummyId)/identity", successStatus: .ok, body: jsonData([
                "credentialBase64": Data(repeating: 0x41, count: 32).base64EncodedString()
            ])),
            participant(.POST, "\(base)/participant/source-installations/\(dummyId)/revoke", successStatus: .ok),
            participant(
                .POST,
                "\(base)/participant/sources/\(dummyId)/account-attributes",
                successStatus: .notFound,
                body: jsonData(Components.Schemas.AccountAttributeObservation(
                    observationId: dummyId.uuidString, attribute: .bloodType, observedAt: Date(timeIntervalSince1970: 1_800_000_000), value: "1"
                ))
            ),
            participant(.GET, "\(base)/participant/sources/\(dummyId)", successStatus: .notFound),
            participant(.POST, "\(base)/participant/sources/\(dummyId)/revoke", successStatus: .notFound),
            participant(
                .POST,
                "\(base)/participant/sources/\(dummyId)/recording-transfers/\(dummyId)/declaration",
                successStatus: .notFound,
                body: jsonData(recordingDeclarationBody())
            ),
            participant(
                .PUT,
                "\(base)/participant/sources/\(dummyId)/recording-transfers/\(dummyId)/content",
                successStatus: .notFound,
                body: Data([0]),
                contentType: .binary
            ),
            participant(.GET, "\(base)/participant/sources/\(dummyId)/recording-transfers/\(dummyId)/receipt", successStatus: .notFound),
            participant(
                .POST,
                "\(base)/participant/sources/\(dummyId)/event-receipts/lookup",
                successStatus: .notFound,
                body: jsonData(Components.Schemas.EventReceiptLookup(
                    producerEventIdentifier: .init(
                        system: "urn:uuid:11111111-1111-4111-8111-111111111111",
                        value: "e0:11111111-1111-4111-8111-111111111111:1"
                    ),
                    payloadSHA256: String(repeating: "0", count: 64),
                    targets: [.init(consentId: dummyId.uuidString, outputFullUrls: ["urn:uuid:point"])]
                ))
            ),
            participant(
                .POST,
                "\(base)/participant/sources/\(dummyId)/events",
                successStatus: .notFound,
                body: jsonData(Components.Schemas.EventSubmission(
                    eventBase64: Data("{}".utf8).base64EncodedString(),
                    targets: [.init(consentId: dummyId.uuidString, outputFullUrls: ["urn:uuid:point"]) ]
                ))
            ),
            participant(
                .POST,
                "\(base)/participant/sources/\(dummyId)/events/batch",
                successStatus: .notFound,
                body: jsonData(Components.Schemas.EventBatchSubmission(events: [.init(eventBase64: "e30=", targets: [])]))
            ),
            participant(
                .POST,
                "\(base)/participant/sources/\(dummyId)/omissions",
                successStatus: .notFound,
                body: jsonData(Components.Schemas.CollectionOmissionSubmission(
                    omissions: [CollectionOmissionTests.omission(source: nil, consents: [dummyId])]
                ))
            ),
            participant(
                .POST,
                "\(base)/participant/sources/\(dummyId)/record-bundles",
                successStatus: .notFound,
                body: jsonData(Components.Schemas.RecordBundleSubmission(bundleBase64: "e30=", records: [
                    .init(
                    commitment: .init(
                        producerEventIdentifier: .init(system: "urn:test", value: "record"),
                        payloadSHA256: String(repeating: "0", count: 64),
                        targets: []
                    ),
                    entryFullUrls: ["urn:test:entry"]
                    )
                ]))
            ),
            participant(
                .POST,
                "\(base)/participant/sources/\(dummyId)/events/\(dummyId)/attributions",
                successStatus: .notFound,
                body: jsonData(Components.Schemas.EventAttribution(
                    commandId: dummyId.uuidString,
                    targets: [.init(consentId: dummyId.uuidString, outputFullUrls: ["urn:uuid:point"])]
                ))
            ),
            participant(
                .POST,
                "\(base)/participant/notification-registrations",
                successStatus: .noContent,
                body: jsonData(["deviceToken": String(repeating: "a", count: 64)])
            ),
            participant(.GET, "\(base)/participant/provider-registrations", successStatus: .ok),
            participant(.GET, "\(base)/participant/provider-connections", successStatus: .ok),
            participant(
                .POST,
                "\(base)/participant/provider-registrations/\(dummyId)/link-intents",
                successStatus: .serviceUnavailable,
                body: jsonData(Components.Schemas.ProviderLinkRequest(redirectId: "native"))
            ),
            participant(
                .POST,
                "\(base)/participant/provider-link-intents/\(dummyId)/complete",
                successStatus: .serviceUnavailable,
                body: jsonData(Components.Schemas.ProviderLinkCompletion(state: String(repeating: "a", count: 43), code: "synthetic-code"))
            ),
            participant(.POST, "\(base)/participant/provider-connections/\(dummyId)/disconnect", successStatus: .serviceUnavailable),
            participant(.GET, "\(base)/participant/studies", successStatus: .ok),
            participant(.GET, "\(base)/participant/studies/\(studyId)/\(dummyRevision)/bundle", successStatus: .notFound),
            participant(.POST, "\(base)/participant/studies/\(studyId)/enrollments", successStatus: .notFound, body: jsonData([String: String]())),
            participant(.GET, "\(base)/participant/tasks/\(dummyTask)/receipt", successStatus: .notFound)
                .with(ifMatch: "\"\(dummyId.uuidString.lowercased())\""),
            participant(.GET, "\(base)/participant/enrollments", successStatus: .ok),
            participant(.GET, "\(base)/participant/enrollments/\(dummyId)/collection-plan", successStatus: .notFound),
            participant(.GET, "\(base)/participant/enrollments/\(dummyId)/tasks", successStatus: .notFound),
            participant(
                .POST,
                "\(base)/participant/tasks/\(dummyTask)/session",
                successStatus: .notFound,
                body: jsonData(["id": UUID().uuidString, "language": "en-US", "startedAt": "2026-01-01T00:00:00Z"])
            )
                .with(ifMatch: "\"1\""),
            participant(
                .POST, "\(base)/participant/tasks/\(dummyTask)/completion", successStatus: .notFound, body: Data("{}".utf8), contentType: .binary
            )
                .with(ifMatch: "\"\(dummyId.uuidString.lowercased())\""),
            participant(
                .POST,
                "\(base)/participant/tasks/\(dummyTask)/failure",
                successStatus: .notFound,
                body: jsonData(["failedAt": "2026-01-01T00:00:00Z"])
            )
                .with(ifMatch: "\"\(dummyId.uuidString.lowercased())\""),
            participant(
                .POST,
                "\(base)/participant/enrollments/\(dummyId)/collection-reconciliations",
                successStatus: .notFound,
                body: jsonData(Components.Schemas.NativeCollectionReconciliationRequest(sourceId: dummyId.uuidString))
            ),
            participant(
                .POST,
                "\(base)/participant/enrollments/\(dummyId)/collection-reconciliations/\(dummyId)/complete",
                successStatus: .notFound,
                body: jsonData(Components.Schemas.NativeCollectionReconciliationRequest(sourceId: dummyId.uuidString))
            ),
            participant(.POST, "\(base)/participant/enrollments/\(dummyId)/withdraw", successStatus: .notFound),
            participant(.GET, "\(base)/participant/enrollments/\(dummyId)/revision-offers", successStatus: .notFound),
            participant(.GET, "\(base)/participant/enrollments/\(dummyId)/consent-presentation?locale=en-US", successStatus: .notFound),
            participant(.GET, "\(base)/participant/enrollments/\(dummyId)/consents", successStatus: .notFound),
            participant(
                .POST,
                "\(base)/participant/enrollments/\(dummyId)/consents",
                successStatus: .notFound,
                body: ConsentRequestFixtures.authorizationBody(),
                contentType: .init(type: "multipart", subType: "form-data", parameters: ["boundary": "AuthTestBoundary"])
            ),
            participant(.GET, "\(base)/participant/enrollments/\(dummyId)/consents/\(dummyId)/pdf", successStatus: .notFound)
        ]
    }
}

private func jsonData(_ dict: [String: Any]) -> Data? {
    try? JSONSerialization.data(withJSONObject: dict)
}

private func jsonData(_ value: some Encodable) -> Data? {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return try? encoder.encode(value)
}

private func profileBody(firstName: String = "Jane") -> [String: String] {
    ParticipantFixtures.profileBody(firstName: firstName)
}

private func studyBody(title: String = "X") -> [String: Any] {
    ["title": title, "sourceLanguage": "en", "icon": "heart"] as [String: Any]
}

private func patchBody() -> [String: Any] {
    ["details": ["sourceLanguage": "en", "content": ["en": ["title": "Updated"]]] as [String: Any]] as [String: Any]
}

private func scheduleBody() -> [String: Any] {
    [
        "scheduleDefinition": [
            "type": "repeated",
            "pattern": ["type": "daily", "hour": 9] as [String: Any]
        ] as [String: Any],
        "completionPolicy": "anytime",
        "notification": false
    ] as [String: Any]
}


private func recordingDeclarationBody() -> [String: Any] {
    let output = "urn:uuid:24622144-883b-4f1a-99a6-054f532482b5"
    let digest = ArtifactStore.digest(Data([0]))
    return [
        "attachmentPath": "recordings/route.csv",
        "outputFullUrl": output,
        "profile": FHIRRecordingProjection.profile,
        "format": FHIRRecordingProjection.routeFormat,
        "effectiveAt": "2026-01-01T00:00:00.000000Z",
        "effectiveEnd": "2026-01-01T00:00:00.000000Z",
        "content": [
            "encoding": "identity", "storedByteCount": 1, "storedSHA256": digest,
            "sourceByteCount": 1, "sourceSHA256": digest
        ] as [String: Any],
        "targets": [["consentId": dummyUUID.uuidString, "outputFullUrls": [output]] as [String: Any]]
    ]
}
