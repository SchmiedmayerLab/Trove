//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// One bounded scheduling step, independently callable with synthetic transports and an explicit clock.
struct ProviderWorkerService: Sendable {
    let store: ProviderWorkerStore
    let workers: [ConnectedProvider: ProviderIngestionService]

    /// Performs at most one piece of work. Returns whether there was any.
    @discardableResult
    func tick(now: Date = Date()) async throws -> Bool {
        for (provider, worker) in workers {
            let changes = try await store.due(.changes, provider: provider, now: now)
            let history = try await store.due(.history, provider: provider, now: now)
            if changes.isEmpty, history.isEmpty, try await store.dueRenewal(provider: provider, now: now) == nil { continue }
            guard let slot = try await store.claim(provider, now: now) else { continue }
            if slot.isMultiple(of: Int64(ProviderWorkerStore.renewalShare)), try await renew(provider, worker: worker, now: now) {
                return true
            }
            let isHistoryFirst = slot.isMultiple(of: Int64(ProviderWorkerStore.historyShare))
            let first: ProviderWorkerStore.Continuation = slot.isMultiple(of: Int64(ProviderWorkerStore.waitingShare)) ? .all : .expiring
            let current = try await store.due(.changes, provider: provider, now: now, first: first)
            for work in isHistoryFirst ? history + current : current + history {
                try Task.checkCancellation()
                do {
                    guard try await worker.perform(work, now: now) else { continue }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let retry as ProviderTransportRetry {
                    try await store.hold(provider, until: retry.notBefore, now: now)
                } catch {
                    // The checkpoint already holds the failure, or the postponement, and its next attempt.
                }
                return true
            }
            if try await renew(provider, worker: worker, now: now) {
                return true
            }
        }
        return false
    }

    /// Renews the token of one idle link. Returns false when none is due.
    private func renew(_ provider: ConnectedProvider, worker: ProviderIngestionService, now: Date) async throws -> Bool {
        guard let connectionID = try await store.dueRenewal(provider: provider, now: now) else {
            return false
        }
        do {
            try await worker.credentialService.renew(connectionID, worker: worker.worker, now: now)
        } catch is CancellationError {
            throw CancellationError()
        } catch let retry as ProviderTransportRetry {
            try await store.hold(provider, until: retry.notBefore, now: now)
        } catch {
            // The connection already holds a refusal. Everything else is tried again after an hour.
        }
        return true
    }
}
