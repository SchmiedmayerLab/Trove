//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveStudyDefinition
import Testing
import TroveAPITypes
import ZIPFoundation


extension StudyBundleStoreTests {
    enum PolicyFixture: CaseIterable {
        case current
        case previous
        case historicalPublisher
        case supportedRoutes
        case missing
        case unreadable
        case wrongRevision
        case unsupportedVersion
    }

    enum ConsentFixture: CaseIterable {
        case absent
        case available
        case missing
        case empty
        case duplicateLocale
    }

    enum FormatFixture: CaseIterable {
        case multilingual
        case canonicallyEquivalentNames
        case missingSchemaVersion
        case malformedSchemaVersion
        case unsupportedSchemaVersion
        case nonExactSchemaVersion
        case missingQuestionnaire
        case duplicateQuestionnaire
        case wrongResourceType
        case malformedQuestionnaire
        case wrongQuestionnaireLanguage
        case missingArticle
        case duplicateArticleLocale
        case unsupportedContractVersion
        case unsupportedContractRevision
        case unsupportedProfile
        case unsupportedAvailableSource
        case supportedNativeMarkedUnavailable
        case workerWrongProfile
        case workerUnknownToken
        case workerOtherProvider
        case workerUnsupportedEndpoint
        case workerIncompletePanel
        case invalidTimeBasis
        case invalidWorkoutRoute
        case invalidProviderWorkoutRoute
        case duplicateAvailability
        case unreadableArticle
        case missingUnavailableRequirements
        case invalidRequirementLevel
        case requiredUnavailable
        case duplicateRequirement
        case invalidEnrollmentDuration
        case invalidMeasurementStart
        case enrollmentExtraField
        case windowExtraField
        case durationExtraField
        case oldestSampleExtraField
        case absoluteExtraField
        case lastExtraField
        case invalidTimeZone
        case invalidProviderID

        static var invalid: [Self] { allCases.filter { $0 != .multilingual && $0 != .canonicallyEquivalentNames } }
    }

    func archive(
        revision: UInt,
        extraPath: String? = nil,
        policy: PolicyFixture = .current,
        consent: ConsentFixture = .absent,
        format: FormatFixture? = nil,
        expandedSizeOffset: Int? = nil
    ) throws -> Data {
        let metadata = StudyDefinition.Metadata(
            id: studyID,
            title: .init([.enUS: "Synthetic study"]),
            explanationText: .init([.enUS: "Synthetic fixture"]),
            shortExplanationText: .init([.enUS: "Fixture"]),
            participationCriterion: true,
            consentFileRef: consent == .absent ? nil : .init(category: .consent, filename: "Consent", fileExtension: "md")
        )
        let questionnaireName = format == .canonicallyEquivalentNames ? "Café" : "check-in"
        let articleName = format == .canonicallyEquivalentNames ? "Entrée" : "welcome"
        let components: [StudyDefinition.Component] = format == nil ? [] : [
            .questionnaire(.init(id: UUID(), fileRef: .init(category: .questionnaire, filename: questionnaireName, fileExtension: "json"))),
            .informational(.init(id: UUID(), fileRef: .init(category: .informationalArticle, filename: articleName, fileExtension: "md")))
        ]
        let definition = StudyDefinition(studyRevision: revision, metadata: metadata, components: components, componentSchedules: [])
        let archive = try Archive(accessMode: .create)
        let rootName = "\(studyID.uuidString).\(StudyBundle.fileExtension)"
        for path in ["resources/", "resources/empty/", "resources/also empty"] {
            try archive.addEntry(with: "\(rootName)/\(path)", type: .directory, uncompressedSize: Int64(0)) { _, _ in Data() }
        }
        try append(try definitionBytes(definition, format: format), path: "\(rootName)/definition.json", to: archive)
        if let format {
            try appendResources(format, rootName: rootName, to: archive)
        }
        try append(Data("Revision \(revision)".utf8), path: "\(rootName)/\(resourceName)", to: archive, compression: .none)
        if let policyBytes = try collectionPolicy(policy, revision: revision, format: format) {
            try append(policyBytes, path: "\(rootName)/collection-policy.json", to: archive)
        }
        if consent == .available || consent == .empty || consent == .duplicateLocale {
            let bytes = consent == .empty ? Data() : Data("Consentimiento del estudio".utf8)
            try append(bytes, path: "\(rootName)/consent/Consent+es-US.md", to: archive)
            if consent == .duplicateLocale {
                try append(bytes, path: "\(rootName)/consent/Consent+es_US.md", to: archive)
            }
        }
        if let extraPath {
            let type: Entry.EntryType = extraPath == "resources/link" ? .symlink : .file
            try append(Data("definition.json".utf8), path: "\(rootName)/\(extraPath)", to: archive, type: type, compression: .none)
        }
        if let expandedSizeOffset {
            let used = archive.reduce(0) { $0 + Int($1.uncompressedSize) }
            let size = PublicationArchiveBudget.maximumExpandedBytes - used + expandedSizeOffset
            try append(Data(count: size), path: "\(rootName)/resources/budget.bin", to: archive)
        }
        return try #require(archive.data)
    }

    private func definitionBytes(_ definition: StudyDefinition, format: FormatFixture?) throws -> Data {
        let encoded = try JSONEncoder().encode(definition)
        var fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        switch format {
        case .missingSchemaVersion: fields["schemaVersion"] = nil
        case .malformedSchemaVersion: fields["schemaVersion"] = []
        case .unsupportedSchemaVersion: fields["schemaVersion"] = "99.0.0"
        case .nonExactSchemaVersion: fields["schemaVersion"] = "\(StudyDefinition.schemaVersion)+synthetic"
        default: return encoded
        }
        return try JSONSerialization.data(withJSONObject: fields)
    }

    private func appendResources(_ format: FormatFixture, rootName: String, to archive: Archive) throws {
        if format != .missingQuestionnaire {
            let basename = format == .canonicallyEquivalentNames ? "Cafe\u{0301}" : "check-in"
            try append(questionnaireBytes(format), path: "\(rootName)/questionnaire/\(basename)+es-ES.json", to: archive)
        }
        if format == .duplicateQuestionnaire {
            let french = questionnaireBytes(language: "fr-FR")
            try append(french, path: "\(rootName)/questionnaire/check-in+fr-FR.json", to: archive)
        }
        if format != .missingArticle {
            let article = format == .unreadableArticle ? Data([0xff]) : Data("# Page de l’étude".utf8)
            let basename = format == .canonicallyEquivalentNames ? "Entre\u{0301}e" : "welcome"
            try append(article, path: "\(rootName)/article/\(basename)+fr-FR.md", to: archive)
            if format == .duplicateArticleLocale {
                try append(article, path: "\(rootName)/article/welcome+fr_FR.md", to: archive)
            }
        }
    }

    func questionnaireBytes(_ format: FormatFixture? = nil, language: String = "es-ES") -> Data {
        let resourceType = format == .wrongResourceType ? "QuestionnaireResponse" : "Questionnaire"
        let itemType = format == .malformedQuestionnaire ? "unknown" : "boolean"
        let language = format == .wrongQuestionnaireLanguage ? "fr-FR" : language
        return Data("""
        {
          "resourceType":"\(resourceType)","id":"check-in","language":"\(language)","status":"active","title":"Registro",
          "url":"https://study.example.test/Questionnaire/check-in","version":"1",
          "item":[{"linkId":"ready","type":"\(itemType)","text":"¿Todo bien?","_text":{"extension":[
            {"url":"http://hl7.org/fhir/StructureDefinition/translation","extension":[
              {"url":"lang","valueCode":"fr-FR"},{"url":"content","valueString":"Tout va bien ?"}
            ]}
          ]}}]
        }
        """.utf8)
    }

    private func collectionPolicy(_ fixture: PolicyFixture, revision: UInt, format: FormatFixture?) throws -> Data? {
        switch fixture {
        case .missing:
            return nil
        case .unreadable:
            return Data("Collection policy".utf8)
        case .historicalPublisher:
            return historicalPolicy()
        case .current, .previous, .supportedRoutes, .wrongRevision, .unsupportedVersion:
            break
        }
        var fields: [String: Any] = [
            "schemaVersion": fixture == .previous ? 6 : (fixture == .unsupportedVersion ? 8 : 7),
            "studyID": studyID.uuidString,
            "revision": fixture == .wrongRevision ? revision + 1 : revision,
            "contractVersion": CollectionContract.version,
            "contractRevision": CollectionContract.revision,
            "valueShape": "profiled-observation",
            "collectionWindow": "retained-measurement-window",
            "enrollmentPeriod": ["calendar": "gregorian", "timeZone": "UTC"],
            "receivesDeviceUnitIdentifiers": false
        ]
        var requirement: [String: Any] = [
            "profile": "https://grovealliance.org/fhir/mobile/StructureDefinition/grove-mobile-heart-rate",
            "sourceKind": "participant-app",
            "includeWorkoutRoutes": false,
            "measurementWindow": ["calendar": "gregorian", "timeZone": "UTC", "start": ["type": "last", "components": ["day": 7]]]
        ]
        if fixture != .previous {
            requirement["requirement"] = "required"
            var unavailable = requirement
            unavailable["sourceTypeIdentifier"] = "synthetic-unavailable-native-source"
            unavailable["requirement"] = format == .requiredUnavailable ? "required" : "optional"
            fields["unavailableRequirements"] = format == .missingUnavailableRequirements ? nil : [unavailable]
        }
        updateContractFixture(format, fields: &fields, requirement: &requirement)
        updatePolicyFixture(format, fields: &fields, requirement: &requirement)
        updateClosedSchemaFixture(format, fields: &fields, requirement: &requirement)
        updateWorkerFixture(format, requirement: &requirement)
        switch (fixture, format) {
        case (.supportedRoutes, _):
            addSupportedRoutes(to: &fields, native: requirement)
        case (.current, nil):
            fields["requirements"] = []
            fields["unavailableRequirements"] = []
        case (_, .duplicateRequirement):
            fields["requirements"] = [requirement, requirement]
        default:
            fields["requirements"] = [requirement]
        }
        return try JSONSerialization.data(withJSONObject: fields)
    }

    private func addSupportedRoutes(to fields: inout [String: Any], native requirement: [String: Any]) {
        let pressure = providerRoute(token: "getmeas:9+10")
            .merging(["profile": CollectionObservationProfile.bloodPressure.rawValue]) { _, profile in profile }
        fields["requirements"] = [requirement, providerRoute(token: "getmeas:11"), pressure] + supportedNativeRoutes()
        // Qualified workers can still be unavailable due to deployment registration.
        fields["unavailableRequirements"] = [
            providerRoute(token: "getmeas:11").merging(["providerRegistrationID": UUID().uuidString]) { _, id in id }
        ]
    }

    private func historicalPolicy() -> Data {
        // Exact schema-6 archive policy from the server's PublicationSchemaVersionTests.
        Data("""
            {"collectionWindow":"retained-measurement-window","contractRevision":"805da4180ac1c42e8d5383a0e74d0f1e91a62a83",\
            "contractVersion":"0.9.0","enrollmentPeriod":{"calendar":"gregorian","timeZone":"UTC"},\
            "receivesDeviceUnitIdentifiers":false,"requirements":[{"includeWorkoutRoutes":false,\
            "profile":"https://grovealliance.org/fhir/mobile/StructureDefinition/grove-mobile-heart-rate","sourceKind":"participant-app"}],\
            "revision":1,"schemaVersion":6,"studyID":"6C2B1F0E-6E8B-4C33-9D0B-0D4C49A50A11","valueShape":"profiled-observation"}
            """.utf8)
    }

    private func supportedNativeRoutes() -> [[String: Any]] {
        [
            [
                "profile": "https://grovealliance.org/fhir/mobile/StructureDefinition/grove-mobile-workout",
                "sourceKind": "participant-app",
                "sourceTypeIdentifier": "HKWorkoutTypeIdentifier",
                "includeWorkoutRoutes": true,
                "requirement": "optional"
            ],
            [
                "profile": "https://grovealliance.org/fhir/healthkit/StructureDefinition/healthkit-cda-document",
                "sourceKind": "participant-app",
                "sourceTypeIdentifier": "HKDocumentTypeIdentifierCDA",
                "timeBasis": "cda-source-document-period",
                "includeWorkoutRoutes": false,
                "requirement": "required"
            ]
        ]
    }

    private func providerRoute(token: String) -> [String: Any] {
        [
            "profile": CollectionObservationProfile.heartRate.rawValue,
            "sourceKind": "server-worker",
            "providerRegistrationID": studyID.uuidString,
            "sourceTypeIdentifier": token,
            "timeBasis": "measurement-time",
            "includeWorkoutRoutes": false,
            "requirement": "optional"
        ]
    }

    private func updatePolicyFixture(_ format: FormatFixture?, fields: inout [String: Any], requirement: inout [String: Any]) {
        switch format {
        case .multilingual:
            requirement = providerRoute(token: "getmeas:11")
            requirement["measurementWindow"] = ["calendar": "gregorian", "timeZone": "America/Future_City"]
            fields["enrollmentPeriod"] = [
                "calendar": "gregorian",
                "timeZone": "America/Future_City",
                "duration": ["month": 1],
                "end": "2027-08-01T00:00:00.123456Z"
            ]
        case .invalidRequirementLevel:
            requirement["requirement"] = "unknown"
        case .invalidEnrollmentDuration:
            fields["enrollmentPeriod"] = ["calendar": "gregorian", "timeZone": "UTC", "duration": ["day": "seven"]]
        case .invalidMeasurementStart:
            requirement["measurementWindow"] = ["calendar": "gregorian", "timeZone": "UTC", "start": ["type": "absolute"]]
        case .invalidProviderID:
            requirement["providerRegistrationID"] = "invalid"
        default:
            break
        }
    }

    private func updateClosedSchemaFixture(_ format: FormatFixture?, fields: inout [String: Any], requirement: inout [String: Any]) {
        switch format {
        case .enrollmentExtraField:
            fields["enrollmentPeriod"] = ["calendar": "gregorian", "timeZone": "UTC", "start": "2027-08-01T00:00:00Z"]
        case .windowExtraField:
            requirement["measurementWindow"] = ["calendar": "gregorian", "timeZone": "UTC", "duration": ["day": 7]]
        case .durationExtraField:
            fields["enrollmentPeriod"] = ["calendar": "gregorian", "timeZone": "UTC", "duration": ["day": 7, "hour": 2]]
        case .oldestSampleExtraField:
            updateStart(["type": "oldestSample", "date": "2027-08-01T00:00:00Z"], requirement: &requirement)
        case .absoluteExtraField:
            updateStart(["type": "absolute", "date": "2027-08-01T00:00:00Z", "components": ["day": 7]], requirement: &requirement)
        case .lastExtraField:
            updateStart(["type": "last", "components": ["day": 7], "date": "2027-08-01T00:00:00Z"], requirement: &requirement)
        case .invalidTimeZone:
            fields["enrollmentPeriod"] = ["calendar": "gregorian", "timeZone": "Europe/../UTC"]
        default:
            break
        }
    }

    private func updateStart(_ start: [String: Any], requirement: inout [String: Any]) {
        requirement["measurementWindow"] = ["calendar": "gregorian", "timeZone": "UTC", "start": start]
    }

    private func updateContractFixture(_ format: FormatFixture?, fields: inout [String: Any], requirement: inout [String: Any]) {
        switch format {
        case .unsupportedContractVersion:
            fields["contractVersion"] = "0.8.3"
        case .unsupportedContractRevision:
            fields["contractRevision"] = String(repeating: "1", count: 40)
        case .unsupportedProfile:
            requirement["profile"] = "https://example.test/unsupported-profile"
        case .unsupportedAvailableSource:
            requirement["sourceTypeIdentifier"] = "unsupported-native-source"
        case .supportedNativeMarkedUnavailable:
            fields["unavailableRequirements"] = [supportedNativeRoutes()[0]]
        case .invalidTimeBasis:
            requirement["timeBasis"] = "clinical-record-download"
        case .invalidWorkoutRoute:
            requirement["includeWorkoutRoutes"] = true
        case .invalidProviderWorkoutRoute:
            requirement["profile"] = "https://grovealliance.org/fhir/mobile/StructureDefinition/grove-mobile-workout"
            requirement["sourceKind"] = "server-worker"
            requirement["providerRegistrationID"] = studyID.uuidString
            requirement["sourceTypeIdentifier"] = "synthetic-provider-workout"
            requirement["includeWorkoutRoutes"] = true
        case .duplicateAvailability:
            var unavailable = requirement
            unavailable["requirement"] = "optional"
            fields["unavailableRequirements"] = [unavailable]
        default:
            break
        }
    }

    private func updateWorkerFixture(_ format: FormatFixture?, requirement: inout [String: Any]) {
        switch format {
        case .workerWrongProfile:
            requirement = providerRoute(token: "getmeas:1")
        case .workerUnknownToken:
            requirement = providerRoute(token: "getmeas:999")
        case .workerOtherProvider:
            requirement = providerRoute(token: "daily_activity")
            requirement["profile"] = "https://grovealliance.org/fhir/mobile/StructureDefinition/grove-mobile-step-count"
        case .workerUnsupportedEndpoint:
            requirement = providerRoute(token: "getactivity:steps")
            requirement["profile"] = "https://grovealliance.org/fhir/mobile/StructureDefinition/grove-mobile-step-count"
        case .workerIncompletePanel:
            requirement = providerRoute(token: "getmeas:9")
            requirement["profile"] = CollectionObservationProfile.bloodPressure.rawValue
        default:
            break
        }
    }

    private func append(
        _ bytes: Data,
        path: String,
        to archive: Archive,
        type: Entry.EntryType = .file,
        compression: CompressionMethod = .deflate
    ) throws {
        try archive.addEntry(with: path, type: type, uncompressedSize: Int64(bytes.count), compressionMethod: compression) { position, size in
            bytes[Int(position)..<(Int(position) + size)]
        }
    }
}


extension StudyBundleStoreTests {
    enum ZIPIssue: CaseIterable {
        case mismatchedExtractionVersion
        case unsupportedExtractionVersion
        case invalidFileType
        case badCRC
        case unusedDeflateBytes
    }

    func zipWithInvalidRecord(_ issue: ZIPIssue) throws -> Data {
        var bytes = try archive(revision: 1)
        let end = bytes.count - 22

        func field(_ offset: Int, _ length: Int) -> Int {
            (0..<length).reduce(0) { $0 | (Int(bytes[offset + $1]) << (8 * $1)) }
        }

        func set(_ offset: Int, _ length: Int, _ value: Int) {
            for index in 0..<length {
                bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index))
            }
        }

        let directory = field(end + 16, 4)
        var records: [Int] = []
        var position = directory
        for _ in 0..<field(end + 10, 2) {
            records.append(position)
            position += 46 + field(position + 28, 2) + field(position + 30, 2) + field(position + 32, 2)
        }
        let central = try #require(records.first { field($0 + 10, 2) == 8 })
        let local = field(central + 42, 4)
        switch issue {
        case .mismatchedExtractionVersion:
            set(local + 4, 2, 10)
        case .unsupportedExtractionVersion:
            set(central + 6, 2, 45)
            set(local + 4, 2, 45)
        case .invalidFileType:
            set(central + 38, 4, 0x1000_0000) // UNIX FIFO
        case .badCRC:
            let wrongCRC = field(central + 16, 4) ^ 1
            set(central + 16, 4, wrongCRC)
            set(local + 14, 4, wrongCRC)
        case .unusedDeflateBytes:
            let count = field(central + 20, 4)
            let payloadEnd = local + 30 + field(local + 26, 2) + field(local + 28, 2) + count
            set(central + 20, 4, count + 1)
            set(local + 18, 4, count + 1)
            set(end + 16, 4, directory + 1)
            for record in records {
                let offset = field(record + 42, 4)
                if offset >= payloadEnd {
                    set(record + 42, 4, offset + 1)
                }
            }
            bytes.insert(0, at: payloadEnd)
        }
        return bytes
    }
}
