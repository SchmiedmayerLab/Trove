// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import ArgumentParser
import Foundation
import TroveAPIClient


struct CreateJob: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "create", abstract: "Store a source document for reviewed instrument authoring.")
    @OptionGroup var connection: ConnectionOptions
    @OptionGroup var draft: DraftAccessOptions
    @Option(transform: CLIInput.uuid) var study: UUID
    @Option(transform: CLIInput.uuid) var revision: UUID
    @Option(help: "Reuse the same UUID for an exact retry.", transform: CLIInput.uuid) var requestID: UUID
    @Option(help: "Source format (text, docx or pdf).", transform: parseFormat) var format: Components.Schemas.AuthoringFormat
    @Option var file: String

    private static func parseFormat(_ value: String) throws -> Components.Schemas.AuthoringFormat {
        guard let format = Components.Schemas.AuthoringFormat(rawValue: value) else {
            throw CLIError.invalidInput
        }
        return format
    }

    func run() async throws {
        let source: Data
        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
            defer { try? handle.close() }
            source = try CLIInput.read(handle, limit: 262_144)
            guard !source.isEmpty else { throw CLIError.invalidInput }
        } catch { throw CLIError.invalidInput }
        let client = try await connection.client(delegated: draft.delegation != nil)
        try CLIInput.write(try await client.createJob(
            study: study,
            revision: revision,
            delegation: draft.delegation,
            source: .init(requestId: requestID.uuidString, format: format, sourceBase64: source.base64EncodedString())
        ))
    }
}
