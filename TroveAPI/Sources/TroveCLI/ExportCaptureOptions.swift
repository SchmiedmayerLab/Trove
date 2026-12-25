// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import ArgumentParser
import Foundation
import TroveAPIClient
import TroveAPITypes


struct ExportCaptureOptions: ParsableArguments {
    private struct Selector: Hashable {
        let profile: Data
        let token: Data?
    }

    @Flag(help: "Exclude tasks, questionnaire responses and their definitions.") var noTasks = false
    @Flag(help: "Exclude clinical documents.") var noClinicalDocuments = false
    @Flag(help: "Exclude all measurement types.") var noMeasurements = false
    @Option(name: .customLong("measurement"), help: "Exact profile URL with optional |source-token. Repeatable.") var measurements: [String] = []
    @Option(help: "Inclusive capture range start as an RFC 3339 timestamp.") var start: String?
    @Option(help: "Exclusive capture range end as an RFC 3339 timestamp.") var end: String?
    @Option(name: .customLong("subject"), help: "Study-scoped subject UUID. Repeatable.", transform: CLIInput.uuid) var subjects: [UUID] = []
    @Flag(help: "Select no study subjects.") var noSubjects = false

    static func confirms(_ returned: Components.Schemas.FrozenExportScope?, requested: Components.Schemas.FrozenExportScope?) -> Bool {
        let full = Components.Schemas.FrozenExportScope(tasksAndQuestionnaires: true, allMeasurements: true, clinicalDocuments: true)
        let expected = requested ?? full
        guard let returned else {
            return requested == nil
        }
        guard expected.tasksAndQuestionnaires == returned.tasksAndQuestionnaires,
              expected.allMeasurements == returned.allMeasurements,
              expected.clinicalDocuments == returned.clinicalDocuments,
              expected.start == returned.start, expected.end == returned.end,
              (expected.subjectIds == nil) == (returned.subjectIds == nil) else { return false }
        guard let subjects = try? Set((expected.subjectIds ?? []).map(CLIInput.uuid)),
              let reportedSubjects = try? Set((returned.subjectIds ?? []).map(CLIInput.uuid)) else { return false }
        return subjects == reportedSubjects && selectors(expected) == selectors(returned)
    }

    private static func selectors(_ scope: Components.Schemas.FrozenExportScope) -> Set<Selector> {
        let items = (scope.measurementTypes ?? []).map {
            Selector(profile: Data($0.profile.utf8), token: $0.sourceTypeIdentifier.map { Data($0.utf8) })
        }
        let profiles = Set(items.filter { $0.token == nil }.map(\.profile))
        return Set(items.filter { $0.token == nil || !profiles.contains($0.profile) })
    }

    private static func measurement(_ value: String) throws -> Components.Schemas.FrozenExportMeasurementType {
        let fields = value.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = fields.first else { throw CLIError.invalidInput }
        let profile = String(first)
        let token = fields.dropFirst().first.map(String.init)
        guard (1...512).contains(profile.utf8.count), !profile.utf8.contains(0),
              URL(string: profile, encodingInvalidCharacters: false)?.scheme != nil,
              token.map({ (1...256).contains($0.utf8.count) && !$0.utf8.contains(0) }) ?? true else {
            throw CLIError.invalidInput
        }
        return .init(profile: profile, sourceTypeIdentifier: token)
    }

    func value() throws -> Components.Schemas.FrozenExportScope? {
        guard measurements.count <= 256, subjects.count <= 1_000, !noMeasurements || measurements.isEmpty, !noSubjects || subjects.isEmpty else {
            throw CLIError.invalidInput
        }
        let selectsCategories = noTasks || noClinicalDocuments || noMeasurements || !measurements.isEmpty
        let selectsSubjects = !subjects.isEmpty || noSubjects
        guard selectsCategories || selectsSubjects || start != nil || end != nil else {
            return nil
        }
        let lower = try start.map(ExportScopeTimestamp.input)
        let upper = try end.map(ExportScopeTimestamp.input)
        if let lower, let upper, lower >= upper {
            throw CLIError.invalidInput
        }
        return try .init(
            tasksAndQuestionnaires: !noTasks,
            allMeasurements: !noMeasurements && measurements.isEmpty,
            measurementTypes: measurements.isEmpty ? nil : measurements.map(Self.measurement),
            clinicalDocuments: !noClinicalDocuments,
            start: lower,
            end: upper,
            subjectIds: subjects.isEmpty && !noSubjects ? nil : subjects.map { $0.uuidString.lowercased() }
        )
    }
}
