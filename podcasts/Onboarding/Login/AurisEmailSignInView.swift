import SwiftUI
import PocketCastsServer
import PocketCastsUtils

/// The single email sign-in: an email, then the 6-digit code the server sent.
/// There is no separate sign-up — a first sign-in IS account creation
/// (accounts.md), and no password ever exists.
struct AurisEmailSignInView: View {
    @EnvironmentObject var theme: Theme
    @ObservedObject var model: AurisEmailSignInModel

    var body: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 16)

            Text(model.stage == .email ? L10n.aurisEmailSignInTitle : L10n.aurisEmailCodeTitle)
                .font(.system(size: 22, weight: .semibold))
                .foregroundColor(theme.primaryText01)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Text(model.stage == .email ? L10n.aurisEmailSignInSubtitle : L10n.aurisEmailCodeSubtitle(model.enteredEmail))
                .font(.system(size: 15))
                .foregroundColor(theme.primaryText01)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            if model.stage == .email {
                TextField(L10n.aurisEmailFieldPlaceholder, text: $model.email)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 32)
            } else {
                TextField(L10n.aurisCodeFieldPlaceholder, text: $model.code)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 32)
            }

            if let error = model.errorMessage {
                Text(error)
                    .font(.system(size: 14))
                    .foregroundColor(theme.primaryText01)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            Button {
                model.primaryTapped()
            } label: {
                if model.isBusy {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                } else {
                    Text(model.stage == .email ? L10n.aurisEmailSendCode : L10n.aurisEmailSignInButton)
                        .font(.system(size: 16, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(RoundedButtonStyle(theme: theme, maxContentSizeCategory: .accessibilityMedium))
            .padding(.horizontal, 32)
            .disabled(model.isBusy)

            if model.stage == .code {
                Button(L10n.aurisEmailResendCode) {
                    model.sendCode()
                }
                .buttonStyle(SimpleTextButtonStyle(theme: theme, maxContentSizeCategory: .accessibilityMedium))
                .disabled(model.isBusy)
            }

            Spacer()
        }
        .background(theme.primaryUi01)
        .onDisappear {
            model.flowExited()
        }
    }
}

@MainActor
final class AurisEmailSignInModel: ObservableObject {
    enum Stage {
        case email
        case code
    }

    @Published var stage: Stage = .email
    @Published var email = ""
    @Published var code = ""
    @Published var errorMessage: String?
    @Published var isBusy = false

    /// The email the code was sent to (stage 2 copy).
    var enteredEmail: String { email }

    private let client: AccountApiClient
    private unowned let coordinator: LoginCoordinator

    nonisolated init(coordinator: LoginCoordinator, client: AccountApiClient = AccountApiClient()) {
        self.coordinator = coordinator
        self.client = client
    }

    func primaryTapped() {
        switch stage {
        case .email:
            sendCode()
        case .code:
            signIn()
        }
    }

    func sendCode() {
        guard !email.isEmpty else { return }
        // The server answers the same for bad, unknown and real addresses so
        // it never reveals whether an account exists; an address that could
        // never receive mail is refused here, on the device, before any
        // request. (Deliberately loose: one @, a dot in the domain, no
        // spaces — a stricter rule would reject addresses that are valid.)
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isPlausibleEmail(trimmed) else {
            errorMessage = L10n.aurisEmailInvalidAddress
            return
        }
        email = trimmed
        isBusy = true
        errorMessage = nil
        Task {
            do {
                try await client.sendEmailCode(email: email)
                stage = .code
                code = ""
            } catch {
                errorMessage = L10n.aurisEmailCodeSendFailed
                FileLog.shared.addMessage("EmailSignIn: send code failed — \(error)")
            }
            isBusy = false
        }
    }

    /// Loose format check: something before the @, a domain with a dot, and
    /// no whitespace anywhere.
    static func isPlausibleEmail(_ candidate: String) -> Bool {
        let parts = candidate.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { return false }
        let domain = parts[1]
        guard let dot = domain.lastIndex(of: "."), dot != domain.startIndex, domain.index(after: dot) < domain.endIndex else { return false }
        return !candidate.contains(where: { $0.isWhitespace })
    }

    func signIn() {
        guard !code.isEmpty else { return }
        isBusy = true
        errorMessage = nil
        coordinator.signInWithEmail(email: email, code: code) { [weak self] error in
            guard let self else { return }
            self.isBusy = false
            if let error {
                self.errorMessage = L10n.aurisEmailSignInFailed
                FileLog.shared.addMessage("EmailSignIn: sign-in failed — \(error)")
            }
        }
    }

    /// Every exit off the email screen — the back button, an edge-swipe pop, the whole
    /// onboarding sheet being dismissed — passes here. Leaving without having signed in
    /// cancels that sign-in, so the next sign-in from anywhere must not finish setup on
    /// its behalf; the success path has already run by the time the screen goes away on
    /// success, so clearing then is harmless.
    func flowExited() {
        coordinator.emailFlowCancelled()
    }
}
