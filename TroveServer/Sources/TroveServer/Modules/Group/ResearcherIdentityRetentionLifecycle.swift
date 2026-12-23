//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Vapor


/// Removes researcher identities after their retention, once an hour while the server runs.
struct ResearcherIdentityRetentionLifecycle: LifecycleHandler {
    private actor Sweep {
        private var task: Task<Void, Never>?

        func start(_ app: Application) {
            guard task == nil else {
                return
            }
            task = Task {
                while !Task.isCancelled {
                    do {
                        try await ResearcherIdentityRepository.purge(on: app.db)
                    } catch {
                        app.logger.error(
                            "Researcher identity retention sweep failed", metadata: ["errorType": .string(String(reflecting: type(of: error)))]
                        )
                    }
                    do { try await Task.sleep(for: .seconds(3600)) } catch { break }
                }
            }
        }

        func stop() async {
            task?.cancel()
            await task?.value
            task = nil
        }
    }

    private let sweep = Sweep()

    func didBootAsync(_ application: Application) async throws {
        await sweep.start(application)
    }

    func shutdownAsync(_ application: Application) async {
        await sweep.stop()
    }
}
