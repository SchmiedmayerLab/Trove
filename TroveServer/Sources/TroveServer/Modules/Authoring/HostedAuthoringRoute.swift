// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveLLM


/// The maintainer's reviewed configuration for one registered route generation.
struct HostedAuthoringRoute: Sendable {
    typealias SessionFactory = @Sendable (
        _ credential: Data, _ outputTokens: Int, _ gate: HostedAuthoringDispatchGate
    ) async throws -> any LLMGenerationSession

    let endpoint: URL
    let model: String
    let budget: HostedAuthoringInference.Budget
    let maximumWireBytes: Int
    let timeout: Duration
    let makeSession: SessionFactory

    var tokens: HostedAuthoringUsage.Tokens {
        .init(input: Int64(budget.inputTokens), output: Int64(budget.outputTokens))
    }

    init(
        endpoint: URL,
        model: String,
        budget: HostedAuthoringInference.Budget,
        maximumWireBytes: Int,
        timeout: Duration,
        makeSession: @escaping SessionFactory
    ) {
        self.endpoint = endpoint
        self.model = model
        self.budget = budget
        self.maximumWireBytes = maximumWireBytes
        self.timeout = timeout
        self.makeSession = makeSession
    }

    func validate() throws {
        guard endpoint.scheme == "https", endpoint.host != nil, endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil,
              !model.isEmpty, (1...2_097_152).contains(maximumWireBytes),
              timeout > .zero, timeout <= .seconds(InferenceLedgerSchema.authoringDispatchWindowSeconds),
              (1...maximumWireBytes).contains(budget.inputBytes), (1...2_097_152).contains(budget.outputBytes),
              tokens.isReservation else {
            throw InferenceConnectionService.Failure.unavailable
        }
    }
}


extension InferenceConnectionService {
    func hostedAuthoringRoute(for credential: ApprovedCredential) throws -> HostedAuthoringRoute {
        guard let registered = configuredRoute(credential.routeID, for: credential.groupID),
              registered.generation == credential.routeGeneration,
              registered.revision.utf8.elementsEqual(credential.routeRevision.utf8), let route = registered.hostedAuthoring else {
            throw Failure.unavailable
        }
        try route.validate()
        return route
    }

    func readHostedCredential(
        _ credential: ApprovedCredential, authorize: @escaping HostedAuthoringDispatchGate.Authorization
    ) async throws -> Data {
        guard let route = configuredRoute(credential.routeID, for: credential.groupID),
              route.generation == credential.routeGeneration,
              route.revision.utf8.elementsEqual(credential.routeRevision.utf8) else { throw Failure.unavailable }
        if credential.source.assignmentID != nil {
            try await authorize {}
        }
        return try await credential.source.read(
            route: route, groupID: credential.groupID, connectionID: credential.connectionID, authorize: authorize
        )
    }
}
