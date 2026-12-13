// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIServer


/// Projects the task store into the Grove Study Exchange. Inputs come from the recorded assignment,
/// the accepted result receipt and the exact definitions retained with the published revision.
enum StudyTaskProjection {
    private static let profiles = "https://grovealliance.org/fhir/study/StructureDefinition/"
    private static let inputSystem = "https://grovealliance.org/fhir/study/CodeSystem/grove-study-task-input"
    private static let sdc = "http://hl7.org/fhir/uv/sdc/CodeSystem/temp"
    private static let statusReasonSystem = "https://grovealliance.org/fhir/study/CodeSystem/grove-study-task-status-reason"
    private static let responseProfile = "https://grovealliance.org/fhir/questionnaire/StructureDefinition/grove-questionnaire-response"

    static func root(_ study: UUID) -> String {
        "urn:trove:study:" + study.uuidString.lowercased()
    }

    static func responseReference(id: UUID, version: Int64) -> String {
        "QuestionnaireResponse/" + id.uuidString.lowercased() + "/_history/" + String(version)
    }

    /// One collection Bundle with the Task and, for a completed occurrence, its version-linked QuestionnaireResponse.
    static func delivery(
        _ member: TaskExportMember,
        pins: StudyTaskDefinitions.Pins,
        questionnaire: String,
        response: Data?,
        maximumBytes: Int = StudyExportLimits.standard.bundleBytes
    ) throws -> Data {
        try deliveryProjection(member, pins: pins, questionnaire: questionnaire, response: response).encoded(maximumBytes: maximumBytes)
    }

    static func deliveryProjection(
        _ member: TaskExportMember, pins: StudyTaskDefinitions.Pins, questionnaire: String, response: Data?
    ) throws -> StudyExportProjection {
        let study = member.instrument.studyID
        let resource = try json(task(member, pins: pins, questionnaire: questionnaire))
        var entries: [StudyProjectionJSON] = [try .object(["fullUrl": .string(root(study) + ":tasks:" + member.occurrence), "resource": resource])]
        switch (member.status, member.completion, response) {
        case let (.completed, completion?, bytes?):
            entries.append(try .object([
                "fullUrl": .string("urn:uuid:" + completion.id.uuidString.lowercased()),
                "resource": .object(result(member, completion: completion, questionnaire: questionnaire, bytes: bytes))
            ]))
        case (.ready, nil, nil), (.failed, nil, nil), (.cancelled, nil, nil):
            break
        default:
            throw ServerError.unexpectedError
        }
        return try StudyExportProjection(fields: fields(id: member.occurrence), count: entries.count) { [entries] in entries[$0] }
    }

    /// The graph and each questionnaire retain their input validation budget.
    static func definitions(_ publication: TaskExportPublication, publicationID: UUID) throws -> StudyExportProjection {
        let graph = try StudyProjectionJSON.readResult(publication.graph)
        guard let entries = graph["entry"]?.array else { throw StudyTaskDefinitions.invalid }
        let components = publication.questionnaires.keys.sorted { $0.uuidString < $1.uuidString }
        let fields = try fields(id: publicationID.uuidString.lowercased())
        return StudyExportProjection(fields: fields, count: entries.count + components.count) { index in
            if index < entries.count {
                return entries[index]
            }
            let component = components[index - entries.count]
            guard let questionnaire = publication.questionnaires[component] else { throw ServerError.unexpectedError }
            return try .object([
                "fullUrl": .string("urn:uuid:" + component.uuidString.lowercased()),
                "resource": StudyProjectionJSON.readResult(questionnaire.bytes)
            ])
        }
    }

    static func enrollmentEntry(study: UUID, enrollment: UUID, endsAt: Date?, capturedAt: Date) throws -> StudyProjectionJSON {
        let identifiers = StudyDataIdentifiers(studyID: study)
        let identifier = try identifiers.enrollmentIdentifier(id: enrollment)
        let subject = try identifiers.subject(enrollmentID: enrollment)
        let studyIdentifier = try identifiers.studyIdentifier
        let ended = endsAt.map { $0 <= capturedAt } ?? false
        let resource: [String: Any] = [
            "resourceType": "ResearchSubject",
            "id": identifier.value,
            "identifier": [["system": identifier.system.rawValue, "value": identifier.value]],
            "status": ended ? "off-study" : "on-study",
            "individual": reference("Patient", subject.system.rawValue, subject.value),
            "study": reference("ResearchStudy", studyIdentifier.system.rawValue, studyIdentifier.value)
        ]
        return try json(["fullUrl": "urn:uuid:" + identifier.value, "resource": resource])
    }

    private static func fields(id: String) throws -> [String: StudyProjectionJSON] {
        try ["resourceType": .string("Bundle"), "id": .string(id), "type": .string("collection")]
    }

    private static func json(_ object: [String: Any]) throws -> StudyProjectionJSON {
        try .readResult(JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
    }

    private static func coding(_ system: String, _ code: String) -> [String: Any] {
        ["coding": [["system": system, "code": code]]]
    }

    private static func reference(_ type: String, _ system: String, _ value: String) -> [String: Any] {
        ["type": type, "identifier": ["system": system, "value": value]]
    }

    private static func task(_ member: TaskExportMember, pins: StudyTaskDefinitions.Pins, questionnaire: String) throws -> [String: Any] {
        let dates = TroveDateTranscoder()
        let root = root(member.instrument.studyID)
        let subject = TaskExportMember.subject(study: member.instrument.studyID, enrollment: member.enrollment)
        let enrollment = try StudyDataIdentifiers(studyID: member.instrument.studyID).enrollmentIdentifier(id: member.enrollment)
        guard [pins.activity, pins.plan, questionnaire].allSatisfy(StudyTaskDefinitions.pinnedCanonical),
              member.assignedAt <= member.lastModified else { throw ServerError.conflict("Invalid task assignment evidence") }
        // A window without an end has no deadline; its start alone is stated.
        var window = ["start": try dates.encode(member.window.start)]
        window["end"] = try member.window.end.map(dates.encode)
        var task: [String: Any] = [
            "resourceType": "Task",
            "id": member.occurrence,
            "meta": ["profile": [profiles + "grove-study-questionnaire-task"]],
            "identifier": [["system": root + ":occurrences", "value": member.occurrence]],
            "instantiatesCanonical": pins.activity,
            "status": member.status.rawValue,
            "intent": "order",
            "code": coding(sdc, "complete-questionnaire"),
            "for": reference("Patient", subject.system, subject.value),
            "authoredOn": try dates.encode(member.assignedAt),
            "lastModified": try dates.encode(member.lastModified),
            "input": [
                ["type": coding(inputSystem, "performance-window"), "valuePeriod": window],
                [
                    "type": coding(inputSystem, "enrollment"),
                    "valueReference": reference("ResearchSubject", enrollment.system.rawValue, enrollment.value)
                ],
                ["type": coding(inputSystem, "protocol"), "valueCanonical": pins.plan],
                ["type": coding(sdc, "questionnaire"), "valueCanonical": questionnaire]
            ]
        ]
        if member.excused {
            guard member.status == .cancelled else { throw ServerError.unexpectedError }
            task["statusReason"] = coding(statusReasonSystem, "excused")
        }
        if let completion = member.completion {
            let link = responseReference(id: completion.id, version: completion.version)
            task["output"] = [["type": coding(sdc, "questionnaire-response"), "valueReference": ["reference": link]]]
        }
        return task
    }

    private static func result(
        _ member: TaskExportMember, completion: TaskExportMember.Completion, questionnaire: String, bytes: Data
    ) throws -> [String: StudyProjectionJSON] {
        let subject = TaskExportMember.subject(study: member.instrument.studyID, enrollment: member.enrollment)
        guard bytes.count <= FHIRValidationClient.maximumBytes, FHIRValidationClient.digest(bytes) == completion.responseDigest else {
            throw ServerError.conflict("Task result checksum or size does not match")
        }
        let authored = try TaskResultEvidence.check(
            bytes,
            opens: max(member.window.start, completion.startedAt.flooredToSecond),
            cutoff: member.window.end,
            subjectSystem: subject.system,
            subjectValue: subject.value
        )
        guard authored == completion.authored, completion.version > 0,
              var response = try StudyProjectionJSON.readResult(bytes).object, response["modifierExtension"] == nil,
              response["resourceType"]?.string == "QuestionnaireResponse", response["status"]?.string == "completed",
              response["questionnaire"]?.string == questionnaire, response["language"]?.string == completion.language,
              response["authored"]?.string == authored else { throw ServerError.conflict("Task result evidence does not match the assignment") }
        // The result keeps its accepted answers. Identity and version come from the receipt.
        let retained = ["resourceType", "status", "questionnaire", "language", "authored", "item", "extension", "contained"]
        response = response.filter { retained.contains($0.key) }
        let identifier = completion.id.uuidString.lowercased()
        response["id"] = try .string(identifier)
        response["subject"] = try json(reference("Patient", subject.system, subject.value))
        response["identifier"] = try json(["system": root(member.instrument.studyID) + ":task-results", "value": identifier])
        response["meta"] = try json(["versionId": String(completion.version), "profile": [responseProfile]])
        return response
    }
}
