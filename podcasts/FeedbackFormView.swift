import SwiftUI

/// Settings → Help & feedback: the app's own feedback form (feedback-and-error-triage.md,
/// "What the apps send"). One message field and a Send button; asks for no name or email.
/// Nothing is sent until Send is tapped, and leaving the form sends nothing.
struct FeedbackFormView: View {
    @EnvironmentObject var theme: Theme
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: FeedbackFormModel
    /// voice-control-core.md `NotYieldingMic`: the form is where the user types and wants
    /// keyboard dictation, so the mic is released to it while the form is on screen.
    @State private var micYield = MicYieldDriver()

    @MainActor
    init(model: FeedbackFormModel? = nil) {
        _model = StateObject(wrappedValue: model ?? FeedbackFormModel())
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let note = model.unavailableNote {
                    Text(note)
                        .font(.footnote)
                        .foregroundColor(theme.primaryText02)
                        .accessibilityIdentifier("feedback_form_unavailable")
                }
                messageField
                if model.state == .failed {
                    Text(L10n.feedbackFormSendFailed)
                        .font(.footnote)
                        .foregroundColor(theme.support05)
                        .accessibilityIdentifier("feedback_form_failed")
                }
                sendButton
            }
            .padding(16)
        }
        .background(theme.primaryUi01)
        .navigationTitle(L10n.feedbackFormTitle)
        .applyDefaultThemeOptions()
        .onChange(of: model.state) { _, state in
            guard state == .sent else { return }
            Toast.show(L10n.feedbackFormSent)
            dismiss()
        }
        .onAppear { micYield.formVisibilityChanged(true) }
        .onDisappear { micYield.formVisibilityChanged(false) }
    }

    private var messageField: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $model.message)
                .font(.body)
                .foregroundColor(theme.primaryText01)
                .frame(minHeight: 180)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(theme.primaryUi02)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(theme.primaryUi05, lineWidth: 1)
                )
                .disabled(!model.isEditable)
                .accessibilityIdentifier("feedback_form_message")
            if model.message.isEmpty {
                Text(L10n.feedbackFormMessagePlaceholder)
                    .font(.body)
                    .foregroundColor(theme.primaryText02)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 12)
                    .allowsHitTesting(false)
            }
        }
    }

    private var sendButton: some View {
        Button {
            Task { await model.send() }
        } label: {
            Text(L10n.feedbackFormSend)
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!model.canSend)
        .accessibilityIdentifier("feedback_form_send")
    }
}

extension FeedbackFormView {
    /// Opens the feedback form modally, wrapped in a navigation controller, the way
    /// Settings → Help & feedback does. Every "contact support" action in the app leads here:
    /// the feedback report is the only way app logs leave the device
    /// (feedback-and-error-triage.md).
    @MainActor
    static func present(from presenter: UIViewController, message: String = "") {
        let model = FeedbackFormModel()
        model.message = message
        let navController = SJUIUtils.navController(for: ThemedHostingController(rootView: FeedbackFormView(model: model)), themeOverride: .light)
        presenter.present(navController, animated: true)
    }
}

#Preview {
    NavigationView {
        FeedbackFormView()
    }
}
