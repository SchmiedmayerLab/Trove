//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


struct S3ObjectStorageConfiguration: Sendable {
    enum Destination: Sendable {
        case compatible(endpoint: String, accessKeyID: String, secretAccessKey: String)
        case awsWebIdentity
    }

    enum Failure: Error {
        case invalidConfiguration
    }

    let destination: Destination
    let bucket: String
    let region: String

    init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        guard let bucket = environment["S3_BUCKET"], !bucket.isEmpty,
              let region = environment["S3_REGION"], !region.isEmpty else { throw Failure.invalidConfiguration }
        self.bucket = bucket
        self.region = region
        let endpoint = environment["S3_ENDPOINT"]
        let accessKey = environment["S3_ACCESS_KEY"]
        let secretKey = environment["S3_SECRET_KEY"]
        switch environment["S3_AUTH_MODE"] ?? "static" {
        case "static":
            guard let endpoint, !endpoint.isEmpty,
                  let accessKey, !accessKey.isEmpty,
                  let secretKey, !secretKey.isEmpty else { throw Failure.invalidConfiguration }
            self.destination = .compatible(endpoint: endpoint, accessKeyID: accessKey, secretAccessKey: secretKey)
        case "aws-web-identity":
            let regionCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789-".utf8)
            guard AWSWorkloadIdentity.usesManagedEndpoints(in: environment), region.utf8.allSatisfy(regionCharacters.contains),
                  endpoint == nil, accessKey == nil, secretKey == nil,
                  let role = environment["AWS_ROLE_ARN"], !role.isEmpty,
                  let tokenFile = environment["AWS_WEB_IDENTITY_TOKEN_FILE"], tokenFile.hasPrefix("/") else {
                throw Failure.invalidConfiguration
            }
            self.destination = .awsWebIdentity
        default:
            throw Failure.invalidConfiguration
        }
    }

    init(endpoint: String, accessKeyId: String, secretAccessKey: String, bucket: String, region: String) {
        self.destination = .compatible(endpoint: endpoint, accessKeyID: accessKeyId, secretAccessKey: secretAccessKey)
        self.bucket = bucket
        self.region = region
    }
}
