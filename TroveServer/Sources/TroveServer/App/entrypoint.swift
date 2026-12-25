//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Logging
import NIOCore
import NIOPosix
import Vapor


@main
enum Entrypoint {
    static func main() async throws {
        do {
            if case let .publisher(arguments) = try CertificatePublisherCommand.dispatch(Array(CommandLine.arguments.dropFirst())) {
                try await CertificatePublisherCommand.run(arguments: arguments)
                return
            }
        } catch {
            FileHandle.standardError.write(Data((CertificatePublisherCommand.failureMessage(error) + "\n").utf8))
            exit(EXIT_FAILURE)
        }

        var env = try Environment.detect()
        try LoggingSystem.bootstrap(from: &env)

        let app = try await Application.make(env)

        do {
            try await configure(app)
            try await app.execute()
        } catch {
            app.logger.report(error: error)
            try? await app.asyncShutdown()
            // An error thrown from main ends in a crash with a backtrace, which can exceed a Job's memory limit and hide the cause.
            if env.isTaskObservationDrain || env.isInferenceProvisioning {
                exit(EXIT_FAILURE)
            }
            throw error
        }
        try await app.asyncShutdown()
    }
}
