import Foundation
import SwiftUI
import PocketCastsServer

class KidsProfileSheetViewModel: ObservableObject {
    @Published private(set) var currentScreen: SheetScreen = .thankYou

    @Published var textToSend = ""

    var onDismissScreenTap: (() -> Void)? = nil
    var onSendFeedbackTap: (() -> Void)? = nil
    /// Delivers the message to the app's feedback form. Set by whoever hosts
    /// the sheet; without one the text has nowhere to go, so the submit
    /// button is never offered.
    var onFeedbackSubmit: ((String) -> Void)? = nil

    var canSendFeedback: Bool {
        onFeedbackSubmit != nil && !textToSend.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var buttonOpacity: Double {
        return canSendFeedback ? 1 : 0.8
    }

    func dismissScreen() {
        Analytics.track(.kidsProfileNoThankYouTapped)
        onDismissScreenTap?()
    }

    func sendFeedback() {
        Analytics.track(.kidsProfileSendFeedbackTapped)
        onSendFeedbackTap?()
        currentScreen = .submit
    }

    /// Hands the text to the feedback form. The sink owns the exit — it
    /// dismisses the sheet and presents the form — so submit does not also
    /// call `onDismissScreenTap` (a second dismiss on the same host mid-flight
    /// can land after the form is up).
    func submitFeedback() {
        guard let onFeedbackSubmit, canSendFeedback else { return }
        Analytics.track(.kidsProfileFeedbackSent)
        onFeedbackSubmit(textToSend)
    }

    enum SheetScreen {
        case thankYou
        case submit
    }
}
