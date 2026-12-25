import SwiftUI

/// A read that failed with nothing saved to show in its place. A lost connection is kept
/// apart from the rest: it is the one the member can do something about.
struct LoadFailure: Equatable {
    let isUnreachable: Bool
    let message: String
    /// What the connection is needed for, on a screen that does something rather than reads.
    private(set) var needsConnection: String? = nil

    init(_ error: Error) {
        if case .networkError = error as? APIError { isUnreachable = true } else { isUnreachable = false }
        message = error.displayMessage
    }

    init(_ error: Error, needsConnection: String) {
        self.init(error)
        if isUnreachable { self.needsConnection = needsConnection }
    }

    init(message: String) {
        isUnreachable = false
        self.message = message
    }
}

/// Stands where the content would have been, shaped like the empty states. `title` says
/// what is missing, and gives way to the connection when that is the cause.
struct LoadFailureView: View {
    let failure: LoadFailure
    let title: String
    let retry: () async -> Void

    @State private var isRetrying = false

    var body: some View {
        EmptyStateView(
            symbol: failure.isUnreachable ? "wifi.slash" : "exclamationmark.triangle",
            title: failure.isUnreachable ? L10n.Errors.unreachableTitle : title,
            detail: failure.isUnreachable ? failure.needsConnection ?? L10n.Errors.unreachableDetail : failure.message
        ) {
            PrimaryButton(title: L10n.Common.tryAgain, isLoading: isRetrying) {
                Task {
                    isRetrying = true
                    await retry()
                    isRetrying = false
                }
            }
            .disabled(isRetrying)
            .accessibilityIdentifier("loadFailure.retry")
        }
    }
}

/// Something the member did that failed, said beside the content it left untouched.
struct ErrorNotice: View {
    let message: String
    /// Whether it is the label of a button that opens something.
    var opens = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(Color("negative"))
                .accessibilityHidden(true)
            Text(message)
                .foregroundStyle(Color("foreground"))
                .fixedSize(horizontal: false, vertical: true)
            if opens {
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color("muted-foreground"))
                    .accessibilityHidden(true)
            }
        }
        .font(.subheadline.weight(.medium))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        // Tinted, because a gray card among a form's gray rows reads as one more field.
        .background(Color("negative").opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        // In a list it is its own card, not a card inside the row's.
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }
}

#Preview {
    ScrollView {
        LoadFailureView(failure: LoadFailure(APIError.networkError(URLError(.notConnectedToInternet))), title: "") {}
        LoadFailureView(failure: LoadFailure(APIError.httpError(500, message: nil)), title: L10n.Groups.loadFailed) {}
        ErrorNotice(message: L10n.Errors.network).padding(20)
    }
    .background(Color("background"))
}
