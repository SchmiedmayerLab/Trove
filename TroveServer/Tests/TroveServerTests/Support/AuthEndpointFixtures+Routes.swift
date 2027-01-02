//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
@testable import TroveServer
import VaporTesting


extension AuthIntegrationTests {
    static func normalizedRoutes(from app: Application) -> Set<String> {
        let healthRoutes = ["GET /\(apiBasePath)/health", "GET /\(apiBasePath)/health/ready"]
        return Set(
            app.routes.all.compactMap { route -> String? in
                let path = route.path
                    .map { component -> String in
                        switch component {
                        case .parameter:
                            return "*"
                        case .constant(let value):
                            return value
                        default:
                            return String(describing: component)
                        }
                    }
                    .joined(separator: "/")
                let normalized = "\(route.method.rawValue) /\(path)"
                return healthRoutes.contains(normalized) ? nil : normalized
            }
        )
    }

    static func normalizedTestedRoutes() -> Set<String> {
        let configuredRequests = InferenceConnectionFirstUseHTTPTests.authRequests()
            + InferenceCredentialSelectionHTTPTests.authRequests()
            + InferencePlatformDefaultEligibilityTests.authRequests()
            + PlatformInferenceCredentialHTTPTests.authRequests()
            + HostedAuthoringFlowTests.authRequests()
            + TeamAdministrationRouteTests.authRequests()
            + TeamMemberRouteTests.authRequests()
            + TeamInvitationRouteTests.authRequests()
        return Set(
            allEndpoints(.dummy)
                .map {
                    "\($0.method.rawValue) /\($0.path.split(separator: "?", maxSplits: 1).first ?? "")"
                        .replacingOccurrences(of: dummyUUID.uuidString, with: "*")
                        .replacingOccurrences(of: dummyRevision, with: "*")
                        .replacingOccurrences(of: dummyTask, with: "*")
                        .replacingOccurrences(of: "/account-attributes/bloodType", with: "/account-attributes/*")
                }
        ).union(configuredRequests.map(\.normalizedRoute))
    }
}
