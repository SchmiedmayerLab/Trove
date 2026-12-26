//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT
//

import Foundation


/// Presentation of existing enrollment authority and a device-local collection stop.
enum ParticipantCollectionStatus: Equatable {
    case active
    case ended
    case locallyStopped
    case withdrawn
    case closed
    case withdrawnAndClosed

    /// Shown with the end date of an enrollment that is still running.
    static var upcomingEndMessage: String {
        String(localized: """
            From then on, you get no new tasks, and the study receives no new measurements. Until the study closes data collection, \
            the app still sends data from before that time. This includes a measurement that started before it and ended later, \
            such as a workout.
            """)
    }

    var label: String {
        switch self {
        case .active: String(localized: "Active")
        case .ended: String(localized: "Ended")
        case .locallyStopped: String(localized: "Collection stopped")
        case .withdrawn: String(localized: "Withdrawn")
        case .closed: String(localized: "Study collection closed")
        case .withdrawnAndClosed: String(localized: "Withdrawn and study collection closed")
        }
    }

    var collectionMessage: String {
        switch self {
        case .active: String(localized: "Using your saved study settings.")
        case .ended:
            String(localized: """
                Your enrollment has ended. You get no new tasks, and the study receives no new measurements. \
                Until the study closes data collection, the app still sends data from before the end that your consent covers. \
                This includes a measurement that started before the end and ended later, such as a workout. \
                Withdrawing stops this at once and is permanent.
                """)
        case .locallyStopped:
            String(localized: "Collection has stopped on this device. If you requested withdrawal, reconnect to confirm it with the study.")
        case .withdrawn: String(localized: "You have withdrawn from this study.")
        case .closed:
            String(localized: """
                The study has closed data collection. Submissions it had not received are no longer accepted. \
                Records still needed by other studies can still be sent.
                """)
        case .withdrawnAndClosed:
            String(localized: """
                You have withdrawn from this study and the study has closed data collection. \
                Records still needed by other studies can still be sent.
                """)
        }
    }

    var isWithdrawn: Bool {
        self == .withdrawn || self == .withdrawnAndClosed
    }

    init(confirmedWithdrawal: Bool, confirmedClosure: Bool, locallyStopped: Bool, endsAt: Date?, now: Date) {
        if confirmedWithdrawal && confirmedClosure {
            self = .withdrawnAndClosed
        } else if confirmedWithdrawal {
            self = .withdrawn
        } else if confirmedClosure {
            self = .closed
        } else if locallyStopped {
            self = .locallyStopped
        } else if endsAt.map({ $0 <= now }) == true {
            self = .ended
        } else {
            self = .active
        }
    }
}
