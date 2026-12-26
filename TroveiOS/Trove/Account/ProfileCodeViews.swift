//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import GroveAccount
import GroveValidation
import SwiftUI


/// A form row that chooses one standard code from a searchable list.
private struct ProfileCodePicker: View {
    let codes: ProfileCodes
    @Binding var selection: String

    @Environment(\.locale) private var locale
    @Environment(ValidationEngine.self) private var validation: ValidationEngine?
    @State private var isPresentingList = false

    var body: some View {
        VStack(alignment: .leading) {
            Button {
                isPresentingList = true
            } label: {
                LabeledContent {
                    if selection.isEmpty {
                        Text("Select")
                    } else {
                        Text(codes.name(of: selection, in: locale) ?? selection)
                    }
                } label: {
                    Text(codes.title)
                        .foregroundStyle(Color.primary)
                }
            }
            if let validation {
                ValidationResultsView(results: validation.displayedValidationResults)
            }
        }
        .sheet(isPresented: $isPresentingList) {
            ProfileCodeList(codes: codes, selection: $selection)
        }
    }
}


/// Shows the localized name of a stored code.
private struct ProfileCodeRow: View {
    let codes: ProfileCodes
    let code: String

    @Environment(\.locale) private var locale

    var body: some View {
        LabeledContent {
            Text(codes.name(of: code, in: locale) ?? code)
        } label: {
            Text(codes.title)
        }
    }
}


/// Chooses the participant's region.
public struct RegionEntryView: DataEntryView {
    @Binding private var value: String

    public var body: some View { ProfileCodePicker(codes: .region, selection: $value) }

    public init(_ value: Binding<String>) {
        _value = value
    }
}


/// Shows the participant's region by name.
public struct RegionDisplayView: DataDisplayView {
    private let value: String

    public var body: some View { ProfileCodeRow(codes: .region, code: value) }

    public init(_ value: String) {
        self.value = value
    }
}


/// Chooses the participant's language.
public struct LanguageEntryView: DataEntryView {
    @Binding private var value: String

    public var body: some View { ProfileCodePicker(codes: .language, selection: $value) }

    public init(_ value: Binding<String>) {
        _value = value
    }
}


/// Shows the participant's language by name.
public struct LanguageDisplayView: DataDisplayView {
    private let value: String

    public var body: some View { ProfileCodeRow(codes: .language, code: value) }

    public init(_ value: String) {
        self.value = value
    }
}


private struct ProfileCodeList: View {
    let codes: ProfileCodes
    @Binding var selection: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var options: [ProfileCodes.Option] = []
    @State private var search = ""

    private var matches: [ProfileCodes.Option] {
        search.isEmpty ? options : options.filter { $0.name.localizedStandardContains(search) }
    }

    var body: some View {
        NavigationStack {
            List(matches) { option in
                Button {
                    selection = option.code
                    dismiss()
                } label: {
                    HStack {
                        Text(option.name)
                            .foregroundStyle(Color.primary)
                        Spacer()
                        if option.code == selection {
                            Image(systemName: "checkmark")
                                .accessibilityHidden(true)
                        }
                    }
                }
                .accessibilityAddTraits(option.code == selection ? .isSelected : [])
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always))
            .navigationTitle(Text(codes.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
            }
        }
        .onAppear { options = codes.options(in: locale) }
    }
}
