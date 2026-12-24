// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import GroveFHIRContract
import ModelsR4


extension FHIRPrimitive where PrimitiveType == FHIRURI {
    /// The address of a Grove constant. A constant without a value is a defect in the pinned Grove release.
    var address: String {
        guard let address = value?.url.absoluteString else {
            preconditionFailure("A Grove URI constant has no value")
        }
        return address
    }
}


extension FHIRPrimitive where PrimitiveType == Canonical {
    /// The address of a Grove profile. A profile without a value is a defect in the pinned Grove release.
    var address: String {
        guard let address = value?.url.absoluteString else {
            preconditionFailure("A Grove profile constant has no value")
        }
        return address
    }
}
