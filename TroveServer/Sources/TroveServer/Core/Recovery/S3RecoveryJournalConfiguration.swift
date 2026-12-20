//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import SotoS3


struct S3RecoveryJournalConfiguration: Sendable {
    let bucket: String
    let region: Region
    let expectedOwner: String
    let expectedRoleARN: String
    let binding: RecoveryJournalBinding

    var s3Endpoint: String { "https://s3.\(region.rawValue).\(region.partition.dnsSuffix)" }
    var s3Host: String { "\(bucket).s3.\(region.rawValue).\(region.partition.dnsSuffix)" }
    var stsHost: String { "sts.\(region.rawValue).\(region.partition.dnsSuffix)" }

    init(
        bucket: String,
        artifactBucket: String,
        region: String,
        expectedOwner: String,
        expectedRoleARN: String,
        binding: RecoveryJournalBinding
    ) throws {
        guard Self.isOrdinaryBucket(bucket), Self.isOrdinaryBucket(artifactBucket), bucket != artifactBucket,
              let awsRegion = Region(awsRegionName: region), expectedOwner.utf8.count == 12,
              expectedOwner.utf8.allSatisfy({ (48...57).contains($0) }),
              Self.isRole(expectedRoleARN, owner: expectedOwner, region: awsRegion), binding.writerEpoch > 0 else {
            throw RecoveryJournalError.wrongBinding
        }
        self.bucket = bucket
        self.region = awsRegion
        self.expectedOwner = expectedOwner
        self.expectedRoleARN = expectedRoleARN
        self.binding = binding
    }

    /// Restrict journal buckets to ordinary dotless DNS names for the regional virtual-hosted TLS endpoint.
    private static func isOrdinaryBucket(_ name: String) -> Bool {
        let alphanumerics = Set("abcdefghijklmnopqrstuvwxyz0123456789".utf8)
        let reservedPrefixes = ["xn--", "sthree-", "amzn-s3-demo-"]
        let reservedSuffixes = ["-s3alias", "--ol-s3", "--x-s3", "--table-s3", "-an"]
        guard (3...63).contains(name.utf8.count), let first = name.utf8.first, let last = name.utf8.last,
              alphanumerics.contains(first), alphanumerics.contains(last),
              name.utf8.allSatisfy({ alphanumerics.contains($0) || $0 == 45 }),
              !reservedPrefixes.contains(where: name.hasPrefix), !reservedSuffixes.contains(where: name.hasSuffix) else {
            return false
        }
        return true
    }

    private static func isRole(_ arn: String, owner: String, region: Region) -> Bool {
        let partition: String
        switch region.partition {
        case .aws: partition = "aws"
        case .awscn: partition = "aws-cn"
        case .awsusgov: partition = "aws-us-gov"
        default: return false
        }
        let prefix = "arn:\(partition):iam::\(owner):role/"
        guard arn.hasPrefix(prefix) else {
            return false
        }
        let parts = arn.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        let roleCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+=,.@_-".utf8)
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy(roleCharacters.contains) }
    }

    func validateWorkload(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        guard AWSWorkloadIdentity.usesManagedEndpoints(in: environment), environment["AWS_ROLE_ARN"] == expectedRoleARN,
              let tokenFile = environment["AWS_WEB_IDENTITY_TOKEN_FILE"], tokenFile.hasPrefix("/"), tokenFile.count > 1,
              !tokenFile.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              ["AWS_REGION", "AWS_DEFAULT_REGION"].allSatisfy({ environment[$0].map { $0 == region.rawValue } ?? true }) else {
            throw RecoveryJournalError.wrongBinding
        }
    }
}
