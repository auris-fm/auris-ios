import SwiftUI
import PocketCastsUtils

/// Shows the default profile image view. No avatar is loaded from a third party
/// (accounts.md: the screen loads no avatar from a third party), so the email or
/// a hash of it never leaves the device.
struct ProfileImage: View {
    @EnvironmentObject var theme: Theme

    var body: some View {
        defaultProfileView
    }

    private var defaultProfileView: some View {
        ZStack {
            theme.primaryUi05
            Image("profileAvatar")
                .renderingMode(.template)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .foregroundColor(theme.primaryUi01)
                .padding()
        }
    }
}
