//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import GroveProviderFHIR


/// A bounded provider page. Transport/conversion failures throw before any checkpoint can advance.
struct ProviderAcquisitionPage: Sendable {
    /// Providers choose their page size. A page with more source rows than this is not used.
    static let maximumRows = 1024
    /// One source row can yield a record for each source token. This matches the staged ordinal range.
    static let maximumRecords = 65_536

    let records: [Data]
    let nextCursor: String?
    let complete: Bool
    /// Counts only source rows positively classified as outside requested scope or explicitly unsupported.
    let excludedRows: Int
    /// Omissions of consented source rows. Out-of-demand rows are counted in `excludedRows` instead.
    var omissions: [ProviderOmission] = []
    /// Change queries only: the provider time that the pass covers after this page.
    var resumeFrom: Int64?
}


/// A consented provider row that is not accepted, entirely or in part, named by its opaque source identity.
struct ProviderOmission: Sendable, Equatable {
    let kind: CollectionOmissionEntry.Kind
    let sourceToken: String
    let recordSystem: String
    let recordValue: String
    let effectiveAt: Date
    let reasons: [CollectionOmissionEntry.Reason]
}


struct ProviderAcquisitionRequest: Sendable {
    enum Query: Sendable, Equatable {
        /// Everything created or modified after a provider time, whatever its measurement time.
        case changes(since: Int64)
        /// Everything measured in the range, in one complete answer.
        case history(Range<Date>)
    }

    let registration: ProviderRegistration
    let query: Query
    let cursor: String?
    /// The provider time that the pass covers according to its earlier pages.
    let resumeFrom: Int64?
    let acquiredAt: Date
    let queryAsOf: Date
    let conversions: ProviderConversionLedger
    let demands: [ProviderDemand]
    let producer: ExchangeProducer
    let scope: ProviderConversionContext.Scope

    var isHistory: Bool {
        if case .history = query { true } else { false }
    }
}


/// Concrete provider clients must select consented elements before constructing FHIR records.
/// A catalog conversion descriptor alone does not qualify an upstream acquisition implementation.
protocol ProviderAcquisitionClient: Sendable {
    var provider: ConnectedProvider { get }
    var qualifiedSourceTokens: Set<String> { get }

    /// Requests every demanded source token at once. A history answer that is not complete and bounded throws
    /// `ProviderFailure.capacityExceeded`, and its range is divided.
    func fetch(_ request: ProviderAcquisitionRequest, credentials: ProviderCredentials) async throws -> ProviderAcquisitionPage
}
