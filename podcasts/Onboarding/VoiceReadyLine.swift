import SwiftUI

/// The "Getting voice ready · N%" line the onboarding shows once the launch download is
/// running (onboarding spec part 1). Hidden entirely once the models are verified —
/// there is nothing to wait for. Free space and failure show their own state here too,
/// so the intro never sits silent over a blocked download.
struct VoiceReadyLine: View {
    @ObservedObject private var status = OnboardingDownloadStatus.shared
    @EnvironmentObject private var theme: Theme

    var body: some View {
        switch status.state {
        case .downloading:
            Text(L10n.onboardingGettingVoiceReady(status.percent))
                .font(.caption)
                .foregroundColor(theme.primaryText02)
        case .needsFreeSpace(let needed):
            Text(L10n.onboardingNeedsFreeSpace(ByteCountFormatter.string(fromByteCount: Int64(needed), countStyle: .file)))
                .font(.caption)
                .foregroundColor(theme.primaryText02)
        case .failed:
            Text(L10n.onboardingDownloadFailed)
                .font(.caption)
                .foregroundColor(theme.primaryText02)
        default:
            EmptyView()
        }
    }
}
