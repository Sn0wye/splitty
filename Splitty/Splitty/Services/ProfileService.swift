import Foundation

enum AvatarKeyUpdate: Equatable {
    case unchanged
    case set(String)
    case remove
}

struct ProfileUpdate {
    var name: String?
    var avatarKey: AvatarKeyUpdate = .unchanged

    var body: [String: Any] {
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        switch avatarKey {
        case .unchanged:
            break
        case .set(let key):
            body["avatarKey"] = key
        case .remove:
            body["avatarKey"] = NSNull()
        }
        return body
    }
}

struct AvatarUpload: Codable, Equatable {
    let key: String
    let uploadURL: URL
    let contentType: String
    let maxBytes: Int

    private enum CodingKeys: String, CodingKey {
        case key, contentType, maxBytes
        case uploadURL = "uploadUrl"
    }
}

final class ProfileService {
    static let shared = ProfileService()

    private let uploadSession: URLSession

    init(uploadSession: URLSession = .shared) {
        self.uploadSession = uploadSession
    }

    func update(_ update: ProfileUpdate) async throws -> User {
        let profile: ProfileResponse = try await APIClient.shared.request(
            endpoint: "/profile",
            method: .PATCH,
            body: update.body
        )
        return profile.user
    }

    /// Applies a profile edit made on this device. `photo` is the image it sets: the upload URL
    /// is asked for here, since one asked for when the photo was chosen would have expired.
    /// Safe to send again: a resend uploads a second copy and the server drops the first.
    func update(_ edit: ProfileEdit, photo: Data?) async throws -> User {
        var request = ProfileUpdate(name: edit.name)
        switch edit.photo {
        case nil:
            break
        case .remove:
            request.avatarKey = .remove
        case .set:
            guard let photo else { throw AvatarUploadError.encodingFailed }
            let slot = try await createAvatarUpload()
            do {
                try await uploadAvatar(photo, to: slot)
            } catch let error as AvatarUploadError {
                throw error
            } catch {
                // Storage failing, or its URL having expired, says nothing about the photo:
                // it is a send that did not get through, not a refusal.
                throw APIError.networkError(error)
            }
            request.avatarKey = .set(slot.key)
        }
        let user = try await update(request)
        if let photo, let url = user.avatarURL { await AvatarImageCache.shared.keep(photo, for: url) }
        return user
    }

    /// Reversible: signing in again reactivates the same account.
    func deactivateAccount() async throws {
        let _: EmptyResponse = try await APIClient.shared.request(
            endpoint: "/profile/deactivate",
            method: .POST
        )
    }

    /// Irreversible: the server replaces the user with a `[removed]` tombstone.
    func deleteAccount() async throws {
        let _: EmptyResponse = try await APIClient.shared.request(
            endpoint: "/profile",
            method: .DELETE
        )
    }

    func createAvatarUpload() async throws -> AvatarUpload {
        try await APIClient.shared.request(
            endpoint: "/profile/avatar/upload-url",
            method: .POST
        )
    }

    /// Upload URLs belong to storage, not the Splitty API. This request deliberately has
    /// no authorization header.
    func uploadAvatar(_ data: Data, to slot: AvatarUpload) async throws {
        guard data.count <= slot.maxBytes else { throw AvatarUploadError.tooLarge }

        var request = URLRequest(url: slot.uploadURL)
        request.httpMethod = HTTPMethod.PUT.rawValue
        request.setValue(slot.contentType, forHTTPHeaderField: "Content-Type")
        let (_, response) = try await uploadSession.upload(for: request, from: data)

        guard let response = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard 200...299 ~= response.statusCode else {
            throw APIError.httpError(response.statusCode, message: nil)
        }
    }
}

enum AvatarUploadError: LocalizedError {
    case invalidImage
    case encodingFailed
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .invalidImage: L10n.Profile.invalidImage
        case .encodingFailed: L10n.Profile.preparationFailed
        case .tooLarge: L10n.Profile.tooLarge
        }
    }
}
