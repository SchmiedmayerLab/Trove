//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Synchronization
import Testing
@testable import TroveServer


extension RefreshNotificationTests {
    @Test(arguments: ["Unregistered", "ExpiredToken"])
    func invalidationUsesUnixMilliseconds(reason: String) {
        let now = Date(timeIntervalSince1970: 1_700_000_001)
        let body = Data(#"{"reason":"\#(reason)","timestamp":1700000000125}"#.utf8)
        #expect(APNsRefreshTransport.unregistered(body, now: now) == .unregistered(at: Date(timeIntervalSince1970: 1_700_000_000.125)))
    }

    @Test(arguments: [
        "{}", #"{"reason":"Unregistered"}"#, #"{"reason":"Unregistered","timestamp":null}"#,
        #"{"reason":"Unregistered","timestamp":"1700000000125"}"#, #"{"reason":"Unregistered","timestamp":1.25}"#,
        #"{"reason":"Unregistered","timestamp":-1}"#, #"{"reason":"Unregistered","timestamp":0}"#,
        #"{"reason":"Unregistered","timestamp":1700000001001}"#, #"{"reason":"unknown","timestamp":1700000000125}"#
    ])
    func invalidRejectionRetainsRegistration(body: String) {
        let now = Date(timeIntervalSince1970: 1_700_000_001)
        #expect(APNsRefreshTransport.unregistered(Data(body.utf8), now: now) == .failed)
    }

    @Test
    func concurrentSendsShareMintAndOnlyTheRejectedGenerationIsInvalidated() async throws {
        let (stream, release) = AsyncStream<Void>.makeStream()
        let gate = Task { for await _ in stream {} }
        let mints = Mutex(0)
        let provider = APNsRefreshTransport.ProviderToken { _ in
            let number = mints.withLock { count in
                count += 1
                return count
            }
            await gate.value
            return "synthetic-\(number)"
        }

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let renewal = start.addingTimeInterval(2400)
        let first = await provider.signingTask(now: start)
        let overlapping = await provider.signingTask(now: renewal)
        release.finish()
        #expect(first == overlapping)
        #expect(try await first.value == "synthetic-1")
        #expect(await provider.signingTask(now: start.addingTimeInterval(2399)) == first)

        let second = await provider.signingTask(now: renewal)
        #expect(try await second.value == "synthetic-2")
        await provider.invalidate(first)
        #expect(await provider.signingTask(now: renewal) == second)
        await provider.invalidate(second)
        let replacement = await provider.signingTask(now: renewal)
        #expect(try await replacement.value == "synthetic-3")
        #expect(mints.withLock { $0 } == 3)
    }

    @Test
    func signingFailureAllowsTheNextSendToMintAgain() async throws {
        struct SigningFailure: Error {}
        let attempts = Mutex(0)
        let provider = APNsRefreshTransport.ProviderToken { _ in
            let attempt = attempts.withLock { count in
                count += 1
                return count
            }
            guard attempt > 1 else { throw SigningFailure() }
            return "synthetic-retry"
        }
        let failed = await provider.signingTask()
        await #expect(throws: SigningFailure.self) { try await failed.value }
        let retry = await provider.signingTask()
        #expect(try await retry.value == "synthetic-retry")
    }
}
