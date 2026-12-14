// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Vapor


/// Erases the documents of expired authoring jobs every five minutes while the server runs.
struct AuthoringRetentionLifecycle: LifecycleHandler {
    private actor Loop {
        private var task: Task<Void, Never>?

        func start(database: any Database, logger: Logger) {
            guard task == nil else {
                return
            }
            task = Task {
                while !Task.isCancelled {
                    do {
                        while try await StudyService.eraseExpiredAuthoringSources(on: database) > 0 {}
                    } catch is CancellationError {
                        break
                    } catch {
                        logger.error("Expired authoring documents could not be erased; retrying")
                    }
                    do { try await Task.sleep(for: .seconds(300)) } catch { break }
                }
            }
        }

        func stop() async {
            task?.cancel()
            await task?.value
            task = nil
        }
    }

    private let loop = Loop()

    func didBootAsync(_ application: Application) async throws {
        await loop.start(database: application.db(.psql), logger: application.logger)
    }

    func shutdownAsync(_ application: Application) async {
        await loop.stop()
    }
}
