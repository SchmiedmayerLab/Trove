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


@main
enum CLIEntryPoint {
    private struct Failure: Encodable {
        let code: String
        let httpStatus: Int?
        let recovery: String?
        var exportId: UUID?
        // Absent rather than empty when the server sent no findings.
        // swiftlint:disable:next discouraged_optional_collection
        var diagnostics: [Components.Schemas.ValidationDiagnostic]?
    }

    static func main() async {
        var command: any ParsableCommand
        do {
            command = try await TroveCommand.asyncParseAsRoot()
        } catch {
            if TroveCommand.exitCode(for: error) == .success {
                TroveCommand.exit(withError: error)
            }
            // Parser diagnostics can include the offending argument verbatim.
            fail("invalid_arguments", status: 64)
        }

        do {
            if var asynchronous = command as? any AsyncParsableCommand {
                try await asynchronous.run()
            } else {
                try command.run()
            }
        } catch let code as ExitCode {
            TroveCommand.exit(withError: code)
        } catch {
            if TroveCommand.exitCode(for: error) == .success {
                TroveCommand.exit(withError: error)
            }
            report(CLIError.sanitized(error), hostedRecovery: (command as? HostedCandidate)?.recoveryHint)
        }
    }

    // Keep the public error codes exhaustive so a new failure cannot silently change the CLI contract.
    // swiftlint:disable:next cyclomatic_complexity
    private static func report(_ error: CLIError, hostedRecovery: String?, export: UUID? = nil) -> Never {
        switch error {
        case .httpStatus(let http):
            let status = writeHTTPFailure(http, hostedRecovery: hostedRecovery, export: export)
            TroveCommand.exit(withError: ExitCode(status))
        case let .refused(http, diagnostics):
            let status = writeHTTPFailure(http, hostedRecovery: hostedRecovery, export: export, diagnostics: diagnostics)
            TroveCommand.exit(withError: ExitCode(status))
        case .invalidCredential: fail("invalid_credential", status: 64)
        case .invalidEndpoint: fail("invalid_endpoint", status: 64)
        case .invalidIdentifier, .invalidInput: fail("invalid_input", status: 64)
        case .outputFailed, .recordingOutputFailed: fail("output_failed", status: 1, recovery: hostedRecovery)
        case let .exportPreparationFailed(export, failure): report(failure, hostedRecovery: nil, export: export)
        case .exportPreparationBlocked: fail("export_preparation_blocked", status: 1, export: export)
        case .exportPreparationPending: fail("export_preparation_pending", status: 1, export: export)
        case .exportOutputFailed: fail("output_failed", status: 1)
        case .exportOutputIsTerminal: fail("terminal_output", status: 64)
        case .exportPublicationFailed: fail("partial_export_output", status: 1)
        case .recordingOutputExists: fail("output_exists", status: 1)
        case .recordingTooLarge: fail("recording_too_large", status: 1)
        case .requestFailed: fail("request_failed", status: 1, recovery: hostedRecovery, export: export)
        case .loginRequired: fail("login_required", status: 10, export: export)
        case .loginUnsupported: fail("login_unsupported", status: 69)
        case .interactiveTerminalRequired: fail("interactive_terminal_required", status: 64)
        case .invalidIssuer: fail("invalid_issuer", status: 64)
        case .identityProviderFailed: fail("identity_provider_failed", status: 1, export: export)
        case .callbackUnavailable: fail("callback_unavailable", status: 1)
        case .loginTimedOut: fail("login_timed_out", status: 1)
        case .loginDenied: fail("login_denied", status: 1)
        case .loginFailed: fail("login_failed", status: 1)
        case .credentialStoreFailed: fail("credential_store_failed", status: 1, export: export)
        case .revocationFailed: fail("revocation_failed", status: 1)
        }
    }

    static func writeHTTPFailure(
        _ http: Int,
        hostedRecovery: String?,
        export: UUID? = nil,
        diagnostics: [Components.Schemas.ValidationDiagnostic] = [],
        to output: FileHandle = .standardError
    ) -> Int32 {
        let code: String
        let status: Int32
        let recovery: String?
        switch http {
        case 401: (code, status, recovery) = ("unauthenticated", 10, nil)
        case 403: (code, status, recovery) = ("forbidden", 11, hostedRecovery)
        case 409, 412: (code, status, recovery) = ("conflict", 12, hostedRecovery)
        case 500...599: (code, status, recovery) = ("http_error", 1, hostedRecovery)
        default: (code, status, recovery) = ("http_error", 1, nil)
        }
        let findings = diagnostics.isEmpty ? nil : diagnostics
        writeFailure(.init(code: code, httpStatus: http, recovery: recovery, exportId: export, diagnostics: findings), to: output)
        return status
    }

    private static func writeFailure(_ failure: Failure, to output: FileHandle) {
        if var data = try? JSONEncoder().encode(["error": failure]) {
            data.append(0x0A)
            try? output.write(contentsOf: data)
        }
    }

    private static func fail(_ code: String, status: Int32, recovery: String? = nil, export: UUID? = nil) -> Never {
        writeFailure(.init(code: code, httpStatus: nil, recovery: recovery, exportId: export), to: .standardError)
        TroveCommand.exit(withError: ExitCode(status))
    }
}
