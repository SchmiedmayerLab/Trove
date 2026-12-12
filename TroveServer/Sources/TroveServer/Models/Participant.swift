//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation


/// Describes the self-identified gender identity.
///
/// Originally defined in Grove's account module.
enum GenderIdentity: String, Sendable, CaseIterable, Identifiable, Hashable, Codable {
    /// Self-identify as female.
    case female
    /// Self-identify as male.
    case male
    /// Self-identify as transgender.
    case transgender
    /// Self-identify as non-binary.
    case nonBinary
    /// Prefer not to state the self-identified gender.
    case preferNotToState

    var id: RawValue { rawValue }
}


final class Participant: Model, @unchecked Sendable {
    static let schema = "participants"

    @ID(key: .id) var id: UUID?

    @Field(key: "identity_provider_issuer") var identityProviderIssuer: String

    @Field(key: "identity_provider_id") var identityProviderId: String

    @Field(key: "first_name") var firstName: String

    @Field(key: "last_name") var lastName: String

    @Field(key: "email") var email: String

    @Field(key: "gender") var gender: GenderIdentity

    @Field(key: "date_of_birth") var dateOfBirth: Date

    @Field(key: "region") var region: String

    @Field(key: "language") var language: String

    @Field(key: "phone_number") var phoneNumber: String

    @Timestamp(key: "created_at", on: .create) var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update) var updatedAt: Date?

    @Children(for: \.$participant) var enrollments: [Enrollment]

    init() {}

    init(
        identityProviderIssuer: String,
        identityProviderId: String,
        firstName: String,
        lastName: String,
        email: String,
        gender: GenderIdentity,
        dateOfBirth: Date,
        region: String,
        language: String,
        phoneNumber: String,
        id: UUID? = nil
    ) {
        self.id = id
        self.identityProviderIssuer = identityProviderIssuer
        self.identityProviderId = identityProviderId
        self.firstName = firstName
        self.lastName = lastName
        self.email = email
        self.gender = gender
        self.dateOfBirth = dateOfBirth
        self.region = region
        self.language = language
        self.phoneNumber = phoneNumber
    }

    /// Whole years from the date of birth to `now`, both read as calendar dates in UTC, the time zone a date of birth
    /// is stored in, so the age near a birthday does not depend on the server's time zone. A year counts once `now`
    /// reaches the birthday's month and day, so a February 29 birthday completes a year on March 1 in common years.
    func age(at now: Date) -> Int? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let birth = calendar.dateComponents([.year, .month, .day], from: dateOfBirth)
        let today = calendar.dateComponents([.year, .month, .day], from: now)
        guard let birthYear = birth.year, let birthMonth = birth.month, let birthDay = birth.day,
              let year = today.year, let month = today.month, let day = today.day else {
            return nil
        }
        let reachedBirthday = (month, day) >= (birthMonth, birthDay)
        return year - birthYear - (reachedBirthday ? 0 : 1)
    }
}
