//
//  GroupFormViewModel.swift
//  Splitty
//

import SwiftUI

/// Backs the sheet used for both creating and editing a group. `existingGroup`
/// decides which of the two it is; everything else is identical.
@MainActor
class GroupFormViewModel: ObservableObject {
    @Published var name: String
    @Published var description: String
    @Published var currency: Currency
    @Published var errorMessage: String?
    @Published var isSaving = false
    
    private let existingGroupId: Int?
    private let savedCurrency: Currency
    /// The values the form opened with, so saving sends only what changed.
    private let saved: GroupEdit
    /// Keeps what is saved without a network.
    private let outbox: Outbox?
    /// Who a new group starts with.
    private let currentUser: @MainActor () -> User?
    
    init(
        existingGroupId: Int? = nil,
        outbox: Outbox? = nil,
        name: String = "",
        description: String = "",
        currency: Currency = .preferred(),
        currentUser: @escaping @MainActor () -> User? = { AuthenticationManager.shared.currentUser }
    ) {
        self.existingGroupId = existingGroupId
        self.name = name
        self.description = description
        self.currency = currency
        self.savedCurrency = currency
        self.saved = GroupEdit(name: name, description: description, currency: currency)
        self.outbox = outbox
        self.currentUser = currentUser
    }
    
    var isEditing: Bool { existingGroupId != nil }

    /// Changing an existing group's currency relabels every amount in it, so the sheet asks
    /// first. A new group has no amounts to relabel.
    var changesCurrency: Bool { isEditing && currency != savedCurrency }
    
    var title: String { isEditing ? L10n.GroupSettings.editGroup : L10n.Groups.newGroup }
    
    var canSave: Bool {
        !TextLimit.cleaned(name).isEmpty && nameMessage == nil && descriptionMessage == nil && !isSaving
    }

    var nameMessage: String? { TextLimit.groupName.message(for: name) }
    var descriptionMessage: String? { TextLimit.groupDescription.message(for: description) }
    
    /// Returns the saved group id on success, nil on failure. The id of a new group the server
    /// has not answered for is a local one.
    func save() async -> Int? {
        guard canSave else { return nil }
        let trimmedName = TextLimit.cleaned(name)
        let trimmedDescription = TextLimit.cleaned(description)
        
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        
        do {
            if let groupId = existingGroupId, let outbox {
                let edit = GroupEdit(name: trimmedName, description: trimmedDescription, currency: currency)
                try await outbox.edit(groupId, to: edit, from: saved)
                return groupId
            } else if let groupId = existingGroupId {
                let group = try await GroupService.shared.updateGroup(
                    id: groupId,
                    name: trimmedName,
                    description: trimmedDescription,
                    currency: changesCurrency ? currency : nil
                )
                return group.id
            } else if let outbox, let user = currentUser() {
                let details = GroupEdit(name: trimmedName, description: trimmedDescription.isEmpty ? nil : trimmedDescription,
                                        currency: currency)
                return try await outbox.createGroup(details, by: user)
            } else {
                let group = try await GroupService.shared.createGroup(
                    name: trimmedName,
                    description: trimmedDescription.isEmpty ? nil : trimmedDescription,
                    currency: currency
                )
                return group.id
            }
        } catch {
            errorMessage = Self.message(for: error)
            return nil
        }
    }
    
    static func message(for error: Error) -> String {
        guard case APIError.httpError(let status, _) = error else {
            return error.displayMessage
        }
        switch status {
        case 400: return L10n.GroupSettings.checkName
        case 403: return L10n.GroupSettings.notMember
        case 404: return L10n.GroupSettings.gone
        default: return L10n.Errors.status(status)
        }
    }
}
