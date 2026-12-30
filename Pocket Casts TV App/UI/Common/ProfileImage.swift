import SwiftUI
import PocketCastsUtils

/// Shows the default profile image view. No avatar is loaded from a third party
/// (accounts.md: the screen loads no avatar from a third party), so the email or
/// a hash of it never leaves the device.
struct ProfileImage: View {
    var body: some View {
        defaultProfileView
    }

    private var defaultProfileView: some View {
        ZStack {
            Image(ImageResource.profileTab)
                .renderingMode(.template)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .padding()
        }
    }
}
