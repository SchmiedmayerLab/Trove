//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// One background notification for one device. It carries no study, participant or clinical content.
struct RefreshNotification: Sendable, Equatable {
    /// The complete payload: a background wake that only requests a collection plan refresh.
    static let payload = Data(#"{"aps":{"content-available":1}}"#.utf8)
    /// APNs can deliver this wake immediately. Missed wakes are covered by the next refresh.
    static let expirationHeader = "0"

    let deviceToken: String
    let payload: Data
    let pushType: String
    let priority: Int

    init(deviceToken: String) {
        self.deviceToken = deviceToken
        self.payload = Self.payload
        // Background notifications must use priority 5; priority 10 is reserved for alerts.
        self.pushType = "background"
        self.priority = 5
    }

    static func isValidDeviceToken(_ token: String) -> Bool {
        token.wholeMatch(of: #/^(?:[0-9a-f]{2}){8,100}$/#) != nil
    }
}


enum RefreshNotificationOutcome: Sendable, Equatable {
    case delivered
    case invalidDeviceToken
    case unregistered(at: Date)
    case failed
}


/// Sends one notification. Implementations never throw and never log device tokens.
protocol RefreshNotificationTransport: Sendable {
    func send(_ notification: RefreshNotification) async -> RefreshNotificationOutcome
}
