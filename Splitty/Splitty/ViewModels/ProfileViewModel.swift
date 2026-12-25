import Foundation

enum AvatarUploadState: Equatable {
    case idle
    case preparing
    case uploading
    case done
    case failed(String)
}

@MainActor
struct ProfileDataSource {
    /// Saves a new name or photo, or removes the photo. False when the change is kept on this
    /// device to be sent later.
    var save: (_ name: String?, _ photo: Data?, _ removesPhoto: Bool) async throws -> Bool
    var prepareAvatar: (Data, AvatarCrop) throws -> Data

    static let live = ProfileDataSource(
        save: { name, photo, removesPhoto in
            switch try await Outbox.shared.submitProfile(name: name, photo: photo, removesPhoto: removesPhoto) {
            case .confirmed: return true
            case .queued: return false
            case .refused(let error): throw error
            }
        },
        prepareAvatar: AvatarImageProcessor.prepare
    )
}

@MainActor
final class ProfileViewModel: ObservableObject {
    @Published var name: String {
        didSet {
            let fitting = TextLimit.profileName.fitting(name)
            if fitting != name { name = fitting }
        }
    }
    @Published private(set) var user: User
    @Published private(set) var uploadState: AvatarUploadState = .idle
    @Published private(set) var isSaving = false
    @Published private(set) var isRemovingAvatar = false
    @Published var errorMessage: String?

    private let dataSource: ProfileDataSource
    private var savedName: String
    private var retryInput: (Data, AvatarCrop)?

    init(user: User, dataSource: ProfileDataSource = .live) {
        self.user = user
        name = user.name
        savedName = user.name
        self.dataSource = dataSource
    }

    /// Follows the signed-in member as the app shows them, unsent changes included. A name
    /// being typed stays.
    func show(_ user: User) {
        let isEditingName = hasUnsavedChanges
        self.user = user
        savedName = user.name
        if !isEditingName { name = user.name }
    }

    var trimmedName: String {
        TextLimit.cleaned(name)
    }

    var nameLength: Int { name.unicodeScalars.count }

    var hasUnsavedChanges: Bool {
        trimmedName != savedName
    }

    var canSave: Bool {
        !isBusy && !trimmedName.isEmpty && trimmedName != savedName
            // What the server calls a deleted account, and keeps for them.
            && trimmedName != MemberDisplay.tombstoneName
    }

    var canRetryUpload: Bool {
        if case .failed = uploadState { return retryInput != nil }
        return false
    }

    var isUploadingAvatar: Bool {
        uploadState == .preparing || uploadState == .uploading
    }

    var isChangingAvatar: Bool { isUploadingAvatar || isRemovingAvatar }
    var canChangeAvatar: Bool { !isBusy }

    private var isBusy: Bool {
        isSaving || isChangingAvatar
    }

    func save() async {
        guard canSave else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        do {
            let name = trimmedName
            _ = try await dataSource.save(name, nil, false)
            self.name = name
            savedName = name
        } catch where error.isCancellation {
            return
        } catch {
            errorMessage = error.displayMessage
        }
    }

    func uploadAvatar(_ sourceData: Data, crop: AvatarCrop) async {
        guard !isBusy else { return }
        retryInput = (sourceData, crop)
        errorMessage = nil

        do {
            uploadState = .preparing
            let photo = try dataSource.prepareAvatar(sourceData, crop)
            uploadState = .uploading
            let isSent = try await dataSource.save(nil, photo, false)
            retryInput = nil
            // A photo that waits is said to by the outbox, for as long as it does.
            uploadState = isSent ? .done : .idle
        } catch where error.isCancellation {
            uploadState = .idle
        } catch {
            uploadState = .failed(error.displayMessage)
        }
    }

    func retryUpload() async {
        guard let retryInput else { return }
        await uploadAvatar(retryInput.0, crop: retryInput.1)
    }

    func removeAvatar() async {
        guard !isBusy else { return }
        isRemovingAvatar = true
        errorMessage = nil
        defer { isRemovingAvatar = false }

        do {
            _ = try await dataSource.save(nil, nil, true)
            uploadState = .idle
        } catch where error.isCancellation {
            return
        } catch {
            errorMessage = error.displayMessage
        }
    }
}
