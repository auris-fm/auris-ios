import SwiftUI
import PocketCastsUtils

/// The shared chrome of every setup screen: the mark with "Auris", the progress
/// meter ("Step N of 4"), and the step inside the design's cream card. No Skip
/// or Not now exists anywhere in setup.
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
        SetupCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image("auris-symbol-small")
                        .resizable()
                        .blendMode(.multiply)
                        .frame(width: 32, height: 32)
                    Text("Auris")
                        .font(.system(size: 21, weight: .bold))
                        .foregroundColor(SetupDesign.ink)
                }
                .padding(.top, 32)

                HStack(spacing: 14) {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(SetupDesign.lightBlue)
                            Capsule()
                                .fill(SetupDesign.deepBlue)
                                .frame(width: SetupDesign.fillFraction(stepNumber: stepNumber, stepCount: stepCount) * proxy.size.width)
                        }
                    }
                    .frame(height: 5)
                    Text(L10n.onboardingSetupStepOf(stepNumber, stepCount))
                        .font(.system(size: 12))
                        .foregroundColor(SetupDesign.muted)
                        .fixedSize()
                }
                .padding(.top, 20)

                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .padding(.horizontal, 22)
        }
    }

}
