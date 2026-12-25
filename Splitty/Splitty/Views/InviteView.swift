import SwiftUI
import UIKit

struct InviteView: View {
    let groupId: Int
    let groupName: String
    var isReview = false
    /// Sends the group first when it was made on this device and is not on the server yet.
    var outbox: Outbox? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var state = CreationState.idle
    @State private var hasStartedCreation = false
    @State private var isCopied = false

    var body: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 24)

            switch state {
            case .idle, .loading:
                ProgressView { Text(L10n.Invite.creating) }
                    .frame(maxWidth: .infinity)

            case .created(let code):
                createdContent(code: code)

            case .failed(let failure):
                LoadFailureView(failure: failure, title: L10n.Invite.createFailed, retry: createInvite)
                    // The screen's own margins already hold it.
                    .padding(.horizontal, -24)
            }

            Spacer(minLength: 24)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color("background"))
        .navigationTitle(Text(L10n.Invite.title))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color("background"), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .task {
            guard !hasStartedCreation else { return }
            hasStartedCreation = true
            if isReview {
                state = .created(code: "SPLTTY")
                return
            }
            await createInvite()
        }
    }

    private func createdContent(code: String) -> some View {
        let text = InviteShareText.make(groupName: groupName, code: code)

        return VStack(spacing: 24) {
            VStack(spacing: 10) {
                Text(L10n.Invite.code)
                    .font(.headline)
                    .foregroundStyle(.secondary)

                Text(code)
                    .font(.system(size: 42, weight: .bold, design: .monospaced))
                    .tracking(6)
                    .textSelection(.enabled)
                    .accessibilityLabel(L10n.Invite.codeA11y(code))
            }

            Text(L10n.Invite.shareHint(groupName))
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)

            VStack(spacing: 12) {
                ShareLink(
                    item: text,
                    subject: Text(L10n.Invite.joinSubject(groupName))
                ) {
                    Label(L10n.Invite.share, systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isReview)

                Button {
                    guard !isCopied else { return }
                    UIPasteboard.general.string = InviteShareText.copyText(code: code)
                    withAnimation(copyAnimation) {
                        isCopied = true
                    }

                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        withAnimation(copyAnimation) {
                            isCopied = false
                        }
                    }
                } label: {
                    Label(L10n.Invite.copy, systemImage: isCopied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(isReview)
                .tint(isCopied ? Color("positive") : .accentColor)
            }
        }
    }

    private var copyAnimation: Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.16)
    }

    @MainActor
    private func createInvite() async {
        state = .loading

        do {
            var groupId = groupId
            if let outbox {
                guard let id = await outbox.serverId(ofGroup: groupId) else {
                    state = .failed(outbox.isOnline
                        ? LoadFailure(message: L10n.Invite.groupNotSent)
                        : LoadFailure(APIError.networkError(URLError(.notConnectedToInternet)),
                                      needsConnection: L10n.NeedsConnection.createInvite))
                    return
                }
                groupId = id
            }
            let invite = try await GroupService.shared.createInvite(groupId: groupId)
            state = .created(code: invite.code)
        } catch is CancellationError {
            state = .failed(LoadFailure(message: L10n.Invite.interrupted))
        } catch {
            state = .failed(LoadFailure(error, needsConnection: L10n.NeedsConnection.createInvite))
        }
    }
}

private enum CreationState {
    case idle
    case loading
    case created(code: String)
    case failed(LoadFailure)
}

enum InviteShareText {
    static func make(groupName: String, code: String) -> String {
        L10n.Invite.shareText(groupName, code)
    }

    static func copyText(code: String) -> String { code }
}

#Preview {
    NavigationStack {
        InviteView(groupId: 1, groupName: "Weekend away")
    }
}
