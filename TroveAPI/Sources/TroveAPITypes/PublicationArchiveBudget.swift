//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

/// Limits for a study publication ZIP, including generated files and explicit directory entries.
public struct PublicationArchiveBudget: Sendable {
    public static let maximumZIPBytes = 50 * 1024 * 1024
    public static let maximumExpandedBytes = 64 * 1024 * 1024
    public static let maximumEntries = 2_048

    private var remainingBytes = UInt64(Self.maximumExpandedBytes)
    private var remainingEntries = Self.maximumEntries

    public init() {}

    /// Accounts for one member. Directories count as entries with zero expanded bytes.
    public mutating func includeEntry(expandedBytes: UInt64) -> Bool {
        guard remainingEntries > 0, expandedBytes <= remainingBytes else {
            return false
        }
        remainingEntries -= 1
        remainingBytes -= expandedBytes
        return true
    }
}
