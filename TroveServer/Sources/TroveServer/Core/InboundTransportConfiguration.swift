//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import NIOSSL
import Vapor


/// A serving process validates its identity at startup and rereads the files for new connections,
/// so a renewed certificate applies without a restart.
struct InboundTransportConfiguration: Sendable {
    enum Failure: Error {
        case missingIdentity
        case invalidIdentity
    }

    let tls: TLSConfiguration?

    init(
        environment: AppEnvironment,
        certificateFile: String?,
        privateKeyFile: String?,
        refreshInterval: Duration = .seconds(60),
        logger: Logger = Logger(label: "trove.inbound-transport")
    ) throws {
        if environment == .development, certificateFile == nil, privateKeyFile == nil {
            tls = nil
            return
        }
        guard let certificateFile, let privateKeyFile else { throw Failure.missingIdentity }
        let identity = try ServingIdentity(
            certificateFile: certificateFile, privateKeyFile: privateKeyFile, refreshInterval: refreshInterval, logger: logger
        )
        var configuration = identity.initial.configuration
        configuration.sslContextCallback = { _, promise in identity.supply(promise) }
        tls = configuration
    }

    func configure(_ application: Application) {
        application.http.server.configuration.tlsConfiguration = tls
    }
}
