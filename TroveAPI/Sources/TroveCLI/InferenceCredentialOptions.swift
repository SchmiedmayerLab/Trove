//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ArgumentParser
import Foundation


#if canImport(Darwin)
import Darwin


#elseif canImport(Glibc)
import Glibc


#endif


struct InferenceCredentialOptions: ParsableArguments {
    @Option(help: "Owner-only regular file containing the exact credential bytes, without a trailing newline.") var credentialFile: String?
    @Flag(help: "Read exact bytes from a pipe, without a trailing newline. Incompatible with --token-stdin.") var credentialStdin = false
    @Option(help: "Request UUID. Reuse it with identical inputs.", transform: InferenceCredentialOptions.validatedKey) var idempotencyKey: String

    private static func validatedKey(_ value: String) throws -> String {
        _ = try CLIInput.uuid(value)
        return value
    }

    // Use the same file restrictions as CredentialInput. Provider secrets have a different byte grammar than bearer tokens.
    private static func readFile(_ path: String) throws -> String {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw CLIError.invalidCredential
        }
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              metadata.st_uid == geteuid(),
              metadata.st_mode & 0o077 == 0,
              metadata.st_size <= 4096 else {
            throw CLIError.invalidCredential
        }
        #if os(macOS)
        if let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(acl))
            throw CLIError.invalidCredential
        }
        guard errno == ENOENT else {
            throw CLIError.invalidCredential
        }
        #endif
        return try readBytes(FileHandle(fileDescriptor: descriptor, closeOnDealloc: false))
    }

    private static func readBytes(_ handle: FileHandle) throws -> String {
        let data = try CLIInput.read(handle, limit: 4096)
        guard !data.isEmpty, data.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw CLIError.invalidCredential
        }
        return String(decoding: data, as: UTF8.self)
    }

    func read(bearerFromStdin: Bool, stdin: FileHandle = .standardInput) throws -> String {
        guard (credentialFile != nil) != credentialStdin, !(credentialStdin && bearerFromStdin) else {
            throw CLIError.invalidCredential
        }
        do {
            if let credentialFile {
                return try Self.readFile(credentialFile)
            }
            var metadata = stat()
            guard fstat(stdin.fileDescriptor, &metadata) == 0,
                  metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFIFO) else {
                throw CLIError.invalidCredential
            }
            return try Self.readBytes(stdin)
        } catch {
            throw CLIError.invalidCredential
        }
    }
}
