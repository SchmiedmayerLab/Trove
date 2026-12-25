// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent


/// Export transactions have their own connections, so that a long one stops neither requests nor the disclosure of ready exports.
struct StudyExportDatabases: Sendable {
    let preparation: any Database
    let disclosure: any Database
}
