//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIServer
import TroveAPITypes


struct ParticipantProfileInput: Sendable {
    var firstName: String
    var lastName: String
    var gender: GenderIdentity
    var dateOfBirth: Date
    var region: String
    var language: String
    var phoneNumber: String

    init(_ schema: Components.Schemas.ParticipantProfileInput) throws {
        self.firstName = schema.firstName
        self.lastName = schema.lastName
        self.gender = switch schema.gender {
        case .female: .female
        case .male: .male
        case .transgender: .transgender
        case .nonBinary: .nonBinary
        case .preferNotToState: .preferNotToState
        }
        // The DATE column holds the day as midnight UTC.
        guard let dateOfBirth = CalendarDate(schema.dateOfBirth)?.start(in: .gmt) else {
            throw ServerError.badRequest("Invalid date format, expected yyyy-MM-dd")
        }
        guard LocaleCodes.regions.contains(schema.region) else {
            throw ServerError.badRequest("Invalid region, expected an ISO 3166-1 alpha-2 code such as US")
        }
        guard LocaleCodes.isLanguageTag(schema.language) else {
            throw ServerError.badRequest("Invalid language, expected a BCP 47 language tag such as en-US")
        }
        self.dateOfBirth = dateOfBirth
        self.region = schema.region
        self.language = schema.language
        self.phoneNumber = schema.phoneNumber
    }
}


extension Components.Schemas.ParticipantProfile {
    init(_ model: Participant) throws {
        let gender: Components.Schemas.GenderIdentity = switch model.gender {
        case .female: .female
        case .male: .male
        case .transgender: .transgender
        case .nonBinary: .nonBinary
        case .preferNotToState: .preferNotToState
        }
        self.init(
            id: try model.requireId().uuidString,
            firstName: model.firstName,
            lastName: model.lastName,
            email: model.email,
            gender: gender,
            dateOfBirth: CalendarDate(model.dateOfBirth, in: .gmt).description,
            region: model.region,
            language: model.language,
            phoneNumber: model.phoneNumber
        )
    }
}
