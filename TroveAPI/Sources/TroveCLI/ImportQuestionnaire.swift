//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ArgumentParser
import Foundation
import TroveAPIClient


struct ImportQuestionnaire: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import",
        abstract: "Import a multilingual FHIR Questionnaire JSON file into a reviewed draft without rewriting the resource."
    )
    private static let administrationLanguageHelp: ArgumentHelp = "An administration language to admit. Repeat for each language."

    @OptionGroup var connection: ConnectionOptions
    @OptionGroup var draft: DraftAccessOptions
    @Option(transform: CLIInput.uuid) var study: UUID
    @Option(help: "The draft revision captured before this import.", transform: CLIInput.uuid) var revision: UUID
    @Option(help: "Component display name; independent of the FHIR resource id.") var name: String
    @Option(help: "Replace this existing questionnaire component at the reviewed revision.", transform: CLIInput.uuid) var component: UUID?
    @Option(name: .customLong("administration-language"), help: Self.administrationLanguageHelp) var administrationLanguages: [String] = []
    @Option(help: "Path to an unmodified UTF-8 FHIR Questionnaire JSON file holding every language.") var file: String

    mutating func run() async throws {
        var input = try CLIInput.questionnaire(file: file, name: name)
        if !administrationLanguages.isEmpty {
            input.administrationLanguages = administrationLanguages
        }
        let client = try await connection.client(delegated: draft.delegation != nil)
        let response = try await client.importQuestionnaire(
            study, revision: revision, delegation: draft.delegation, input: input, component: component
        )
        try CLIInput.write(response)
    }
}
