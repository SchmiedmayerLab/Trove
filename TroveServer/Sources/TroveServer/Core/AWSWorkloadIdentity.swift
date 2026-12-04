// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


enum AWSWorkloadIdentity {
    /// Soto also consults the process environment for its internal STS endpoint.
    static func usesManagedEndpoints(in environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        [
            "AWS_ENDPOINT_URL",
            "AWS_ENDPOINT_URL_STS",
            "AWS_ENDPOINT_URL_S3"
        ].allSatisfy { environment[$0] == nil }
    }
}
