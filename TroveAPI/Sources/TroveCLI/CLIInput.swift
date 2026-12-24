//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import OpenAPIRuntime
import TroveAPIClient
import TroveAPITypes


enum CLIError: Error, CustomStringConvertible, Equatable {
    case invalidIdentifier
    case invalidEndpoint
    case invalidCredential
    case invalidInput
    case outputFailed
    case exportPreparationBlocked
    case exportPreparationPending
    /// The preparation of this export failed or was not observed to finish.
    indirect case exportPreparationFailed(UUID, CLIError)
    case exportOutputFailed
    case exportOutputIsTerminal
    case exportPublicationFailed
    case recordingOutputFailed
    case recordingOutputExists
    case recordingTooLarge
    case requestFailed
    case httpStatus(Int)
    /// A rejection whose response explains it with typed findings.
    case refused(Int, [Components.Schemas.ValidationDiagnostic])
    case loginRequired
    case loginUnsupported
    case interactiveTerminalRequired
    case invalidIssuer
    case identityProviderFailed
    case callbackUnavailable
    case loginTimedOut
    case loginDenied
    case loginFailed
    case credentialStoreFailed
    case revocationFailed

    var description: String {
        switch self {
        case .invalidIdentifier:
            "Expected a UUID."
        case .invalidEndpoint:
            "Use an HTTPS API base URL without credentials, query or fragment. HTTP requires an explicitly allowed loopback address."
        case .invalidCredential:
            "Provide one credential source: an owner-only regular file, piped standard input or, on macOS, a `trove login` sign-in. "
                + "The bearer token must be nonempty and bounded."
        case .invalidInput:
            "Cannot read the JSON input, or it does not match the operation's API schema."
        case .outputFailed:
            "Cannot write the JSON result. The operation may have succeeded; verify its state before trying again."
        case .exportPreparationPending:
            "The archive was not ready within the waiting time. Preparation continues on the server; "
                + "continue with trove export execute."
        case let .exportPreparationFailed(export, failure):
            "Export \(export.uuidString): \(failure.description)"
        case .exportPreparationBlocked:
            "Preparation is blocked. Ask a study administrator to check requester access and member eligibility. "
                + "The original requester can retry with trove export execute after the issue is resolved."
        case .exportOutputFailed:
            "Cannot stage the export archive."
        case .exportOutputIsTerminal:
            "The archive is binary. Redirect standard output to a file or a pipe."
        case .exportPublicationFailed:
            "Cannot finish writing the verified export archive. Standard output may contain a partial archive."
        case .recordingOutputFailed:
            "Cannot save the recording. No partial output was published."
        case .recordingOutputExists:
            "The output already exists. Choose a new path; existing files are never replaced."
        case .recordingTooLarge:
            "The recording exceeds the configured byte limit. No output was published."
        case .requestFailed:
            "The request failed or the reply could not be decoded. No automatic retry was attempted; verify state before retrying a write."
        case .refused(let status, _):
            "The server rejected the request (HTTP \(status)). The diagnostics name what to correct."
        case .httpStatus(412):
            "The draft changed. Read and review the current draft before submitting a new revision. Your changes were not applied."
        case .httpStatus(let status):
            "The server rejected the request (HTTP \(status)). No automatic retry was attempted."
        case .loginRequired:
            "No usable sign-in for this server and client. Run `trove login` (with `--draft-editor` for commands that use "
                + "`--delegation`), or supply --token-file or --token-stdin."
        case .loginUnsupported:
            "Sign-in and stored credentials are available on macOS only. Supply tokens with --token-file or --token-stdin."
        case .interactiveTerminalRequired:
            "Sign-in needs an interactive terminal and a browser. For automation, supply tokens with --token-file or --token-stdin."
        case .invalidIssuer:
            "Use an HTTPS issuer URL without credentials, query or fragment. HTTP requires an explicitly allowed loopback address."
        case .identityProviderFailed:
            "The identity provider request failed or its reply was not acceptable. Nothing was stored."
        case .callbackUnavailable:
            "Cannot listen on 127.0.0.1:\(LoopbackCallback.port) for the sign-in callback. Close the program using it and try again."
        case .loginTimedOut:
            "Sign-in was not completed within five minutes. Nothing was stored."
        case .loginDenied:
            "The identity provider ended the sign-in with an error. Nothing was stored."
        case .loginFailed:
            "The sign-in callback did not belong to this sign-in or had no authorization code. Nothing was stored."
        case .credentialStoreFailed:
            "Cannot read or update the stored sign-in in the Keychain. Run `trove login` again."
        case .revocationFailed:
            "The local sign-in was removed, but the identity provider did not confirm the revocation. "
                + "Its refresh token stays valid until it expires."
        }
    }

    /// Like `sanitized`, but a cancellation stays a cancellation. A partial archive on standard output stays reported as such.
    static func preservingCancellation(_ error: any Error) -> any Error {
        let failure = sanitized(error)
        if failure == .exportPublicationFailed {
            return failure
        }
        if ((error as? ClientError)?.underlyingError ?? error) is CancellationError || Task.isCancelled {
            return CancellationError()
        }
        return failure
    }

    static func sanitized(_ error: any Error) -> CLIError {
        if let safe = error as? CLIError {
            return safe
        }
        if let client = error as? ClientError, let safe = client.underlyingError as? CLIError {
            return safe
        }
        return .requestFailed
    }
}


enum CLIInput {
    static func uuid(_ value: String) throws -> UUID {
        guard let uuid = UUID(uuidString: value) else {
            throw CLIError.invalidIdentifier
        }
        return uuid
    }

    /// Decodes a request body from a file with `CodingUserInfoKey.rejectsUnknownMembers` set, so schemas that appear only
    /// in requests and hand-written content types refuse undeclared members locally; the server checks the rest.
    static func decode<Value: Decodable>(_ type: Value.Type, file: String) throws -> Value {
        do {
            let decoder = JSONDecoder()
            decoder.userInfo[.rejectsUnknownMembers] = true
            return try decoder.decode(type, from: data(file: file))
        } catch {
            throw CLIError.invalidInput
        }
    }

    /// The component input carrying the file's exact text as its one multilingual resource.
    static func questionnaire(file: String, name: String) throws -> Components.Schemas.QuestionnaireComponentInput {
        struct ResourceHeader: Decodable {
            let resourceType: String
        }
        do {
            let data = try data(file: file)
            // Decoding must not drop or replace bytes (for example a byte order mark), so export reproduces the file.
            guard let text = String(data: data, encoding: .utf8), Data(text.utf8) == data,
                  try JSONDecoder().decode(ResourceHeader.self, from: data).resourceType == "Questionnaire" else {
                throw CLIError.invalidInput
            }
            return .init(name: name, data: QuestionnaireContent(questionnaire: text))
        } catch {
            throw CLIError.invalidInput
        }
    }

    private static func data(file: String) throws -> Data {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
        defer { try? handle.close() }
        return try read(handle, limit: 8 * 1024 * 1024)
    }

    static func read(_ handle: FileHandle, limit: Int) throws -> Data {
        var data = Data()
        while let chunk = try handle.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else {
                throw CLIError.invalidInput
            }
        }
        return data
    }

    static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(TroveDateTranscoder().encode(date))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    static func write<Value: Encodable>(_ value: Value) throws {
        do {
            try FileHandle.standardOutput.write(contentsOf: encode(value))
        } catch {
            throw CLIError.outputFailed
        }
    }

    /// Writes the bytes unchanged, without a trailing newline.
    static func writeExact(_ data: Data, to output: FileHandle = .standardOutput) throws {
        do {
            try output.write(contentsOf: data)
        } catch {
            throw CLIError.outputFailed
        }
    }

    static func revisionHeader(_ revision: UUID) -> String {
        "\"\(revision.uuidString.lowercased())\""
    }
}
