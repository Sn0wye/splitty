import Foundation
import Testing
import UIKit
@testable import Splitty

@MainActor
struct ProfileViewModelTests {
    @Test func saveGateRequiresAChangedValidNameAndClosesDuringSave() async {
        var viewModel: ProfileViewModel!
        let source = ProfileDataSource(
            save: { _, _, _ in
                #expect(viewModel.canSave == false)
                return true
            },
            prepareAvatar: { _, _ in Data() }
        )
        viewModel = ProfileViewModel(user: Self.user, dataSource: source)

        #expect(viewModel.canSave == false)
        viewModel.name = "   "
        #expect(viewModel.canSave == false)
        viewModel.name = "Gabriel Snow"
        #expect(viewModel.canSave)

        await viewModel.save()

        #expect(viewModel.canSave == false)
        #expect(viewModel.name == "Gabriel Snow")
    }

    @Test func trimsTheSavedNameAndCapsTypingAtSixtyCharacters() async {
        var submittedName: String?
        let source = ProfileDataSource(
            save: { name, _, _ in
                submittedName = name
                return true
            },
            prepareAvatar: { _, _ in Data() }
        )
        let viewModel = ProfileViewModel(user: Self.user, dataSource: source)

        viewModel.name = String(repeating: "a", count: 60) + "   "
        #expect(viewModel.name.count == 60)
        await viewModel.save()

        #expect(submittedName == String(repeating: "a", count: 60))
    }

    @Test func aRefusedNameStaysInTheFieldWithTheReason() async {
        let source = ProfileDataSource(save: { _, _, _ in throw ProfileTestError.failed }, prepareAvatar: { _, _ in Data() })
        let viewModel = ProfileViewModel(user: Self.user, dataSource: source)
        viewModel.name = "Gabriel Snow"

        await viewModel.save()

        #expect(viewModel.errorMessage == "Upload failed")
        #expect(viewModel.name == "Gabriel Snow")
        #expect(viewModel.canSave)
    }

    @Test func aProfileThatChangesUnderneathKeepsANameBeingTyped() {
        let viewModel = ProfileViewModel(user: Self.user, dataSource: .unused)

        viewModel.show(Self.updatedUser(name: "Gabi"))
        #expect(viewModel.name == "Gabi")
        #expect(!viewModel.hasUnsavedChanges)

        viewModel.name = "Gabriel S"
        viewModel.show(Self.updatedUser(name: "Gabriel Snow"))
        #expect(viewModel.name == "Gabriel S")
        #expect(viewModel.hasUnsavedChanges)
    }

    @Test func unsavedChangesTrackTheNameDraft() {
        let viewModel = ProfileViewModel(user: Self.user, dataSource: .unused)

        #expect(!viewModel.hasUnsavedChanges)
        viewModel.name = "Gabriel Snow"
        #expect(viewModel.hasUnsavedChanges)
        viewModel.name = "Gabriel"
        #expect(!viewModel.hasUnsavedChanges)
        viewModel.name = "  Gabriel  "
        #expect(!viewModel.hasUnsavedChanges)
    }

    @Test func mapsTheProfileResponseWithoutWeakeningUserDecoding() throws {
        let payload = #"{"id":1,"name":"Gabriel","email":"gabriel@example.com","avatarUrl":"https://img.example/avatar.jpg"}"#

        let profile = try JSONDecoder().decode(ProfileResponse.self, from: Data(payload.utf8))
        let user = profile.user

        #expect(user.name == "Gabriel")
        #expect(user.createdAt.isEmpty)
        #expect(user.updatedAt.isEmpty)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(User.self, from: Data(payload.utf8))
        }
    }

    @Test func staleMemberDisplayResolvesFromTheSignedInUser() {
        let member = GroupMember(
            id: 4,
            userId: Self.user.id,
            name: "Old name",
            email: Self.user.email,
            avatarUrl: "https://img.example/old.jpg"
        )
        let updatedUser = Self.updatedUser(
            name: "Gabriel Snow",
            avatarURL: URL(string: "https://img.example/new.jpg")
        )

        let display = MemberDisplay(member).resolved(currentUser: updatedUser)

        #expect(display.name == "Gabriel Snow")
        #expect(display.avatarURL == URL(string: "https://img.example/new.jpg"))
    }

    @Test(arguments: [true, false])
    func anUploadSaysItIsDoneOnlyOnceSent(isSent: Bool) async {
        var viewModel: ProfileViewModel!
        let source = ProfileDataSource(
            save: { name, photo, removesPhoto in
                #expect(viewModel.uploadState == .uploading)
                #expect(name == nil)
                #expect(photo == Data([1, 2, 3]))
                #expect(!removesPhoto)
                return isSent
            },
            prepareAvatar: { _, _ in
                #expect(viewModel.uploadState == .preparing)
                return Data([1, 2, 3])
            }
        )
        viewModel = ProfileViewModel(user: Self.user, dataSource: source)

        await viewModel.uploadAvatar(Data([9]), crop: .fullImage)

        #expect(viewModel.uploadState == (isSent ? .done : .idle))
        #expect(!viewModel.canRetryUpload)
    }

    @Test(arguments: [true, false])
    func aFailedUploadCanBeRetried(failsPreparing: Bool) async {
        var shouldFail = true
        let source = ProfileDataSource(
            save: { _, _, _ in
                if !failsPreparing, shouldFail { throw ProfileTestError.failed }
                return true
            },
            prepareAvatar: { _, _ in
                if failsPreparing, shouldFail { throw ProfileTestError.failed }
                return Data([1])
            }
        )
        let viewModel = ProfileViewModel(user: Self.user, dataSource: source)

        await viewModel.uploadAvatar(Data([9]), crop: .fullImage)
        #expect(viewModel.uploadState == .failed("Upload failed"))
        #expect(viewModel.canRetryUpload)

        shouldFail = false
        await viewModel.retryUpload()
        #expect(viewModel.uploadState == .done)
    }

    @Test func removingAnAvatarSendsAnExplicitNull() {
        let body = ProfileUpdate(avatarKey: .remove).body

        #expect(body.keys.sorted() == ["avatarKey"])
        #expect(body["avatarKey"] is NSNull)
    }

    fileprivate static let user = User(
        id: 1,
        name: "Gabriel",
        email: "gabriel@example.com",
        avatarURL: URL(string: "https://img.example/old.jpg"),
        createdAt: "",
        updatedAt: ""
    )

    private static func updatedUser(name: String, avatarURL: URL? = nil) -> User {
        User(
            id: 1,
            name: name,
            email: "gabriel@example.com",
            avatarURL: avatarURL,
            createdAt: "",
            updatedAt: ""
        )
    }
}

private enum ProfileTestError: LocalizedError {
    case failed

    var errorDescription: String? { "Upload failed" }
}

private extension ProfileDataSource {
    static let unused = ProfileDataSource(save: { _, _, _ in true }, prepareAvatar: { _, _ in Data() })
}
