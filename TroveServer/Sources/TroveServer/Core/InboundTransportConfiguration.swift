//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import NIOSSL
import Synchronization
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


/// The certificate chain and key that the server presents, reread from their files at most once per interval.
///
/// A renewal that cannot be read or does not form a valid pair, for example while only one of the two files has
/// changed, keeps the previous identity in use; the next check reads the files again.
final class ServingIdentity: Sendable {
    struct Loaded: Sendable {
        let certificateBytes: [UInt8]
        let keyBytes: [UInt8]
        let configuration: TLSConfiguration

        var override: NIOSSLContextConfigurationOverride {
            var override = NIOSSLContextConfigurationOverride()
            override.certificateChain = configuration.certificateChain
            override.privateKey = configuration.privateKey
            return override
        }
    }

    private struct State {
        var current: Loaded
        var checked: ContinuousClock.Instant
    }

    let initial: Loaded
    private let certificateFile: String
    private let privateKeyFile: String
    private let refreshInterval: Duration
    private let logger: Logger
    private let state: Mutex<State>

    init(certificateFile: String, privateKeyFile: String, refreshInterval: Duration, logger: Logger) throws {
        do {
            initial = try Self.load(
                certificate: Self.readPEM(certificateFile), key: Self.readPEM(privateKeyFile)
            )
        } catch {
            // Never include key material or filesystem details in startup diagnostics.
            throw InboundTransportConfiguration.Failure.invalidIdentity
        }
        self.certificateFile = certificateFile
        self.privateKeyFile = privateKeyFile
        self.refreshInterval = refreshInterval
        self.logger = logger
        state = Mutex(State(current: initial, checked: .now))
    }

    /// The identity that new handshakes use, without reading the files.
    var current: Loaded {
        state.withLock { $0.current }
    }

    /// Completes a handshake's promise at once, or after reading the files off the event loop when they are due.
    func supply(_ promise: EventLoopPromise<NIOSSLContextConfigurationOverride>) {
        let fresh: Loaded? = state.withLock { state in
            let now = ContinuousClock.now
            guard state.checked.duration(to: now) >= refreshInterval else { return state.current }
            state.checked = now
            return nil
        }
        if let fresh {
            promise.succeed(fresh.override)
        } else {
            promise.completeWithTask { self.refresh().override }
        }
    }

    /// Reads both files and adopts them when they changed and form a valid pair.
    @discardableResult
    func refresh() -> Loaded {
        let previous = current
        let certificate: [UInt8]
        let key: [UInt8]
        do {
            (certificate, key) = (try Self.readPEM(certificateFile), try Self.readPEM(privateKeyFile))
        } catch {
            logger.warning("The serving identity files cannot be read; the loaded identity stays in use.")
            return previous
        }
        guard certificate != previous.certificateBytes || key != previous.keyBytes else { return previous }
        guard let renewed = try? Self.load(certificate: certificate, key: key) else {
            logger.warning("The serving identity files do not hold a valid certificate and key; the loaded identity stays in use.")
            return previous
        }
        state.withLock { $0.current = renewed }
        logger.notice("Loaded the renewed serving identity for new connections.")
        return renewed
    }
}


extension ServingIdentity {
    private static func load(certificate: [UInt8], key: [UInt8]) throws -> Loaded {
        let certificates = try NIOSSLCertificate.fromPEMBytes(certificate)
        guard !certificates.isEmpty else { throw InboundTransportConfiguration.Failure.invalidIdentity }
        let privateKey = try NIOSSLPrivateKey(bytes: key, format: .pem) { (_: NIOSSLPassphraseSetter<[UInt8]>) in
            // Daemons must never prompt on stdin for an encrypted key.
            throw InboundTransportConfiguration.Failure.invalidIdentity
        }
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: certificates.map { .certificate($0) }, privateKey: .privateKey(privateKey)
        )
        configuration.minimumTLSVersion = .tlsv12
        // A context accepts only a key that matches the leaf certificate.
        _ = try NIOSSLContext(configuration: configuration)
        return Loaded(certificateBytes: certificate, keyBytes: key, configuration: configuration)
    }

    private static func readPEM(_ path: String) throws -> [UInt8] {
        guard path.hasPrefix("/") else { throw InboundTransportConfiguration.Failure.invalidIdentity }
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? file.close() }
        let maximumBytes = 1_048_576
        let bytes = try file.read(upToCount: maximumBytes + 1) ?? Data()
        guard !bytes.isEmpty, bytes.count <= maximumBytes else { throw InboundTransportConfiguration.Failure.invalidIdentity }
        return Array(bytes)
    }
}
