//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import Trove


@MainActor
struct TroveAPIModuleTests {
    /// The client is only built in `configure()`. Before that runs callers must get an error
    /// rather than a crash, which is what the implicitly unwrapped optional used to give them.
    @Test
    func requireClientThrowsBeforeConfigure() throws {
        let module = TroveAPIModule()

        var thrown: (any Error)?
        #expect(throws: TroveAccountError.self) {
            do {
                _ = try module.requireClient()
            } catch {
                thrown = error
                throw error
            }
        }
        guard case .clientUnavailable? = thrown as? TroveAccountError else {
            Issue.record("expected clientUnavailable, got \(String(describing: thrown))")
            return
        }
    }
}


struct ConfigTests {
    /// The redirect URI is assembled from the scheme, so a malformed scheme previously
    /// crashed on a force unwrap.
    @Test
    func redirectURIIsWellFormed() {
        let uri = Config.keycloakRedirectURI

        #expect(uri.scheme == Config.keycloakRedirectScheme)
        #expect(uri.host == "callback")
    }

    @Test
    func endpointsAreAbsolute() {
        #expect(Config.apiBaseURL.scheme?.hasPrefix("http") == true)
        #expect(Config.keycloakIssuer.scheme?.hasPrefix("http") == true)
        #expect(!Config.keycloakClientID.isEmpty)
    }
}


struct LoadingStateTests {
    private enum TestError: Error {
        case failed
    }

    @Test
    func preservesResolvedValueWhileRefreshingAndAfterFailure() {
        var state = LoadingState<[Int]>.loaded([1, 2, 3])

        state.beginLoading()
        #expect(state.isLoading)
        #expect(state.value == [1, 2, 3])

        state.reject(with: TestError.failed)
        #expect(!state.isLoading)
        #expect(!state.isLoaded)
        #expect(state.value == [1, 2, 3])
        #expect(state.error != nil)
    }

    @Test
    func distinguishesInitialFailureFromLoadedEmptyValue() {
        var failedState = LoadingState<[Int]>.idle
        failedState.beginLoading()
        failedState.reject(with: TestError.failed)

        let loadedState = LoadingState<[Int]>.loaded([])

        #expect(failedState.value == nil)
        #expect(loadedState.value?.isEmpty == true)
        #expect(loadedState.isLoaded)
    }

    @Test
    func cancellationRestoresPreviousValue() {
        var state = LoadingState<[Int]>.loaded([1])

        state.beginLoading()
        state.cancelLoading()

        #expect(state.isLoaded)
        #expect(state.value == [1])
    }
}
