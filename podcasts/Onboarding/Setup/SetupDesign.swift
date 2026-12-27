import SwiftUI

/// The onboarding design's shared palette and components, matching core
/// `docs/design/onboarding/setup.html`. The screens are light-only: the design
/// specifies one cream card on a warm page, so the colours are fixed, not
/// adaptive.
enum SetupDesign {
    /// Page behind the card.
    static let page = Color(red: 0.953, green: 0.929, blue: 0.871)
    /// The card and the light buttons on it.
    static let card = Color(red: 0.980, green: 0.961, blue: 0.925)
    /// Headings, brand, demo panel background, primary button background.
    static let ink = Color(red: 0.078, green: 0.149, blue: 0.235)
    /// Body copy.
    static let body = Color(red: 0.133, green: 0.220, blue: 0.361)
    /// Secondary copy, the step label, demo captions.
    static let muted = Color(red: 0.290, green: 0.357, blue: 0.463)
    /// Track, progress, borders, pill backgrounds.
    static let lightBlue = Color(red: 0.769, green: 0.839, blue: 0.894)
    /// Progress fill and the quiet action colour.
    static let deepBlue = Color(red: 0.165, green: 0.306, blue: 0.467)
    /// Number circles and the quote panel.
    static let paleBlue = Color(red: 0.890, green: 0.925, blue: 0.953)

    /// The large heading: light weight, tight leading; the tracking lives on
    /// the Text (`-0.7`, per the design's later overriding rules).
    static let titleFont = Font.system(size: 34, weight: .light)
        .leading(.tight)
    /// Card copy.
        /// The download bar's unfilled track in the heard panel: the design's dark grey.
    static let downloadTrack = Color(red: 0.231, green: 0.231, blue: 0.231)
static let bodyFont = Font.system(size: 16)
    /// The meter fills to the step the screen is on (step 1 of 4 is 25%), clamped to [0, 1].
    static func fillFraction(stepNumber: Int, stepCount: Int) -> Double {
        guard stepCount > 0 else { return 0 }
        return min(1, max(0, Double(stepNumber) / Double(stepCount)))
    }

    /// The demo panel's big centred line.
    static let demoFont = Font.system(size: 23, weight: .semibold)
    /// The small caption inside the demo panel ("Waiting for an external mic").
    static let waveFont = Font.system(size: 13, weight: .bold)
}

/// The card every setup step lives in: rounded, warm, filling the screen above
/// the primary action, with the page cream showing around and below it.
/// The screen the design gives every step: the card colour edge to edge, the
/// content inset 32/22/22. One surface, no frame — each `<article>` in the
/// design's setup.html is the whole phone screen.
struct SetupCard<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ZStack {
            SetupDesign.card.ignoresSafeArea()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 32)
                .padding(.horizontal, 22)
                .padding(.bottom, 22)
        }
    }
}

/// The primary action: dark pill, cream label, pinned to the bottom of the
/// screen by the caller's layout.
struct SetupPrimaryButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(SetupDesign.card)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(SetupDesign.ink)
                .clipShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }
}

/// A quiet action: centred, deep blue, no border ("Listen without voice").
struct SetupQuietButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(SetupDesign.deepBlue)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }
}

/// A secondary provider action: outlined, card-coloured ("Continue with email").
struct SetupProviderButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(SetupDesign.body)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(SetupDesign.card)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(SetupDesign.lightBlue, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}

/// The dark panel a step demonstrates things in: a small caption line and a
/// large centred line ("Waiting for an external mic" / "Say "Auris"").
struct SetupDemoPanel<Caption: View, Demo: View>: View {
    /// A caption-only panel (connected headset) drops the big line's 36pt padding.
    var compact = false
    @ViewBuilder let caption: () -> Caption
    @ViewBuilder let demo: () -> Demo

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            caption()
                .font(SetupDesign.waveFont)
                .foregroundColor(SetupDesign.lightBlue)
            demo()
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(SetupDesign.demoFont)
                .foregroundColor(SetupDesign.card)
                .multilineTextAlignment(.leading)
                .padding(.vertical, compact ? 0 : 36)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(SetupDesign.ink)
        .clipShape(RoundedRectangle(cornerRadius: 22))
    }
}

/// One numbered row of step 2: a circled number, a pill heading, a muted line.
struct SetupNumberedRow: View {
    let number: Int
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text("\(number)")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(SetupDesign.ink)
                .frame(minWidth: 36, minHeight: 36)
                .background(Circle().fill(SetupDesign.paleBlue))
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(SetupDesign.ink)
                Text(detail)
                    .font(SetupDesign.bodyFont)
                    .lineSpacing(3) // the design's 16px/1.4 body leading
                    .foregroundColor(SetupDesign.muted)
            }
        }
    }
}

/// The quoted example on the account step: pale blue, large, rounded.
struct SetupQuotePanel: View {
    let quote: String

    var body: some View {
        Text(quote)
            .font(.system(size: 21, weight: .semibold))
            .fixedSize(horizontal: false, vertical: true)
            .foregroundColor(SetupDesign.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .background(SetupDesign.paleBlue)
            .clipShape(RoundedRectangle(cornerRadius: 20))
    }
}
