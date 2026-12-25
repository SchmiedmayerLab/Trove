//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

/// The history before the change feed, reported apart from current data.
enum ProviderHistoryState: Sendable, Equatable { case loading, complete, failing }
