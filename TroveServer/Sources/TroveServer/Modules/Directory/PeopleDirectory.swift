//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// A person as the directory returns them: the identity that invitations name and the allowed fields the directory
/// disclosed to the application's credential.
struct DirectoryPerson: Sendable, Equatable {
    let identity: String
    let displayName: String?
    let email: String?
}

/// An institutional directory that finds people for the invitation form. It only reads; nothing it returns is stored.
protocol PeopleDirectory: Sendable {
    /// Up to `limit` people whose identity or allowed fields match the lowercase ASCII query.
    func search(_ query: String, limit: Int) async throws -> [DirectoryPerson]
    /// The person with exactly this identity, or nil when the directory does not know it.
    func lookUp(_ identity: String) async throws -> DirectoryPerson?
}
