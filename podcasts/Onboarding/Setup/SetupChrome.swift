import SwiftUI
import PocketCastsUtils

/// The shared chrome of every setup screen: the mark with "Auris" and the five-step
/// progress bar ("Step N of 5"). No Skip or Not now exists anywhere in setup.
struct SetupChrome<Content: View>: View {
    let stepNumber: Int
    let stepCount: Int
    let content: Content

    init(stepNumber: Int, stepCount: Int, @ViewBuilder content: () -> Content) {
        self.stepNumber = stepNumber
        self.stepCount = stepCount
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image("auris-symbol-small")
                    .resizable()
                    .renderingMode(.template)
                    .foregroundColor(.primary)
                    .frame(width: 24, height: 24)
                Text("Auris")
                    .font(.system(size: 17, weight: .semibold))
            }
            .padding(.top, 16)

            ProgressView(value: Double(stepNumber), total: Double(stepCount))
                .progressViewStyle(SetupProgressStyle())
                .padding(.top, 12)

            Text(L10n.onboardingSetupStepOf(stepNumber, stepCount))
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .padding(.top, 6)

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(.horizontal, 16)
    }
}

/// The five-step progress bar: segments, not a smooth fill, so "Step N of 5" reads at a glance.
struct SetupProgressStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { geo in
            HStack(spacing: 4) {
                ForEach(1...5, id: \.self) { segment in
                    Capsule()
                        .fill(segment <= Int((configuration.fractionCompleted ?? 0) * 5 + 0.001) ? Color.primary : Color.secondary.opacity(0.3))
                }
            }
        }
        .frame(height: 4)
    }
}
