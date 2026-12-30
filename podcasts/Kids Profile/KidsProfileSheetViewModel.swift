import Foundation
import SwiftUI
import PocketCastsServer

class KidsProfileSheetViewModel: ObservableObject {
    @Published private(set) var currentScreen: SheetScreen = .thankYou

    @Published var textToSend = ""

    var onDismissScreenTap: (() -> Void)? = nil
    var onSendFeedbackTap: (() -> Void)? = nil

    var canSendFeedback: Bool {
        !textToSend.trimmingCharacters(in: .whitespaces).isEmpty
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

    func submitFeedback() {
        Analytics.track(.kidsProfileFeedbackSent)

        onDismissScreenTap?()
    }

    enum SheetScreen {
        case thankYou
        case submit
    }
}
