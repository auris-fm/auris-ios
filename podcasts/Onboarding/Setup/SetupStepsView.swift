import SwiftUI

/// Step 1 — headset. Checks for an external microphone on its own and shows the
/// name once one connects; without one, "Skip voice control" goes straight to
/// the account step.
struct SetupHeadsetStepView: View {
    @Binding var model: SetupHeadsetModel
    /// The unsupported-language offer. On a phone whose language has no voice support,
    /// step 1 says so in one line and offers the 8 supported languages instead of the
    /// headset check; choosing one writes the choice and starts its download, and the
    /// offer hides so step 1 shows the headset check. "Skip voice control" goes to
    /// step 5 with voice off.
    var offer: VoiceLanguageOfferModel? = nil
    let onContinue: () -> Void
    let onListenWithoutVoice: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let offer, offer.showsOffer {
                Spacer()

                VoiceLanguageOfferView(model: offer)

                Spacer()

                SetupQuietButton(title: L10n.onboardingSetupListenWithoutVoice, action: onListenWithoutVoice)
                    .padding(.bottom, 8)
            } else {
                Text(L10n.onboardingSetupHeadsetTitle)
                    .font(SetupDesign.titleFont)
                    .tracking(-0.7)
                    .foregroundColor(SetupDesign.body)

                Text(L10n.onboardingSetupHeadsetBody)
                    .font(SetupDesign.bodyFont)
                    .foregroundColor(SetupDesign.muted)
                    .padding(.bottom, 8)

                // Connected: the mic's name is the caption and the panel shrinks to it.
                // Waiting: the caption is the status and the big line explains what appears
                // here once the mic connects.
                if model.canContinue {
                    SetupDemoPanel(compact: true) {
                        Text(ExternalMicrophoneProbe.connectedTitle(for: ExternalMicrophoneProbe.currentRouteInputs))
                    } demo: {
                        EmptyView()
                    }
                } else {
                    SetupDemoPanel {
                        Text(L10n.onboardingSetupHeadsetWaiting)
                    } demo: {
                        Text(L10n.onboardingSetupHeadsetDemoBody)
                    }
                }

                Text(L10n.onboardingSetupHeadsetNoMicNeeded)
                    .font(SetupDesign.bodyFont)
                    .foregroundColor(SetupDesign.muted)

                Spacer()

                if model.canContinue {
                    SetupPrimaryButton(title: L10n.onboardingSetupContinue, action: onContinue)
                }
                // Stays in both states: voice is optional even once a mic connects.
                // Deliberate difference from the design: no "Check again" button — the
                // probe watches the route and the panel updates live.
                SetupQuietButton(title: L10n.onboardingSetupListenWithoutVoice, action: onListenWithoutVoice)
                    .padding(.top, 8)
                    .padding(.bottom, 8)
            }
        }
        .padding(.top, 38)
        .padding(.bottom, 0)
    }
}

/// Step 2 — microphone. Says what the microphone is used for, then asks the
/// system only on tap.
struct SetupMicrophoneStepView: View {
    @Binding var model: SetupMicrophoneModel
    let onAllowTapped: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.onboardingSetupMicrophoneTitle)
                .font(SetupDesign.titleFont)
                .tracking(-0.7)
                .foregroundColor(SetupDesign.body)

            Text(L10n.onboardingSetupMicrophoneIntro)
                .font(SetupDesign.bodyFont)
                .foregroundColor(SetupDesign.muted)
                .padding(.bottom, 8)

            SetupNumberedRow(number: 1,
                             title: L10n.onboardingSetupMicRowExternalTitle,
                             detail: L10n.onboardingSetupMicRowExternalBody)
                .padding(.bottom, 9)
            SetupNumberedRow(number: 2,
                             title: L10n.onboardingSetupMicRowOnDeviceTitle,
                             detail: L10n.onboardingSetupMicRowOnDeviceBody)
                .padding(.bottom, 9)
            SetupNumberedRow(number: 3,
                             title: L10n.onboardingSetupMicRowRouterTitle,
                             detail: L10n.onboardingSetupMicRowRouterBody)

            Spacer()

            SetupPrimaryButton(title: L10n.onboardingSetupAllowMicrophone, action: onAllowTapped)
        }
        .padding(.top, 38)
        .padding(.bottom, 0)
    }
}

/// Step 3 — wake word. A wave while listening, "I heard you" on detection; a
/// miss keeps listening with a hint rather than moving on. "Continue" is the
/// way forward after the name is heard; while the download still runs the
/// screen says so and shows its progress.
struct SetupWakeWordStepView: View {
    @Binding var model: SetupWakeWordModel
    /// The download progress shown after the name is heard (nil when it is done).
    var downloadPercent: Int? = nil
    let onHeard: () -> Void
    let onContinue: () -> Void
    /// Where "capture is actually running" comes from: followed as the voice service appears.
    @State private var listening = SetupWakeWordListening()
    /// The microphone's smoothed input level (0…1), which drives the wave's swing.
    @State private var micLevel = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.didHearYou ? L10n.onboardingSetupHeardYou : L10n.onboardingSetupWakeTitle)
                .font(SetupDesign.titleFont)
                .tracking(-0.7)
                .foregroundColor(SetupDesign.body)

            // Heard: the body switches to the confirmation ("Your microphone and wake word
            // work."); before it is heard the body explains what to say.
            Text(model.didHearYou ? L10n.onboardingSetupHeardWorks : L10n.onboardingSetupWakeBody)
                .font(SetupDesign.bodyFont)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundColor(SetupDesign.muted)
                .padding(.bottom, 8)

            if model.didHearYou {
                // Heard: the dark panel stays at the listening size, the caption becomes the
                // detection line top-left. While the download runs, the "Getting voice ready ·
                // N%" line and its bar sit inside the panel.
                SetupDemoPanel {
                    Text(L10n.onboardingSetupHeardDemoLabel)
                } demo: {
                    VStack(alignment: .leading, spacing: 12) {
                        if let downloadPercent {
                            Text(L10n.onboardingGettingVoiceReady(downloadPercent))
                                .font(SetupDesign.demoFont)
                            ProgressView(value: Double(downloadPercent), total: 100)
                                .progressViewStyle(SetupDownloadProgressStyle())
                        }
                    }
                }

                if let footline = model.heardFootline(downloadPercent: downloadPercent) {
                    // Downloading: the "You can go on…" line under the panel.
                    Text(footline)
                        .font(SetupDesign.bodyFont)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundColor(SetupDesign.muted)
                }
            } else {
                // Listening: the "“Auris”" line stays, and the wave below it breathes with
                // the microphone's real input level rather than a canned sine
                // (onboarding.md: "The screen shows a wave while it listens").
                SetupDemoPanel {
                    Text(ExternalMicrophoneProbe.connectedTitle(for: ExternalMicrophoneProbe.currentRouteInputs))
                } demo: {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L10n.onboardingSetupWakeDemoLine)
                        SetupListeningWave(level: micLevel)
                            .accessibilityIdentifier("setup.wake.wave")
                    }
                }
            }

            if model.retryHintShown {
                Text(L10n.onboardingSetupWakeHint)
                    .font(SetupDesign.bodyFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundColor(SetupDesign.muted)
            }

            Spacer()

            if model.didHearYou {
                SetupPrimaryButton(title: L10n.onboardingSetupContinue, action: onContinue)
                    .accessibilityIdentifier("setup.wake.continue")
            }
        }
        .padding(.top, 38)
        .padding(.bottom, 0)
        // The detector feeds `onHeard` when the bundled wake-word model confirms the name.
        .onReceive(NotificationCenter.default.publisher(for: .onboardingWakeWordHeard)) { _ in
            onHeard()
        }
        // A miss is 8 seconds of active listening with no detection: the model counts only while
        // capture is actually running, not while blocked.
        .onAppear {
            listening.start(
                onRunning: { running in
                    model.captureChanged(running: running)
                },
                onLevel: { level in
                    micLevel = level
                }
            )
        }
        .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { _ in
            model.tick()
        }
    }
}

/// The download bar inside the heard panel: an 8pt fully rounded bar, pale
/// card-coloured track under the light blue fill.
struct SetupDownloadProgressStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(SetupDesign.downloadTrack)
                Capsule()
                    .fill(SetupDesign.lightBlue)
                    .frame(width: (configuration.fractionCompleted ?? 0) * proxy.size.width)
            }
        }
        .frame(height: 8)
    }
}

/// The wave step 3 shows while it listens (onboarding.md: "The screen shows a wave while it
/// listens"): a sine line that moves while the wake-word model is listening, breathing with the
/// microphone's real input level (`level`, 0…1; a quiet floor keeps it visible when silent). It is
/// not drawn once the name is heard — the step's heard branch replaces it with the download panel.
/// With Reduce Motion on the wave stays still.
struct SetupListeningWave: View {
    /// The microphone's smoothed input level, 0…1. Drives the swing from a quiet floor.
    var level: Double = 0

    var body: some View {
        TimelineView(.animation(paused: UIAccessibility.isReduceMotionEnabled)) { context in
            Canvas { canvas, size in
                let time = context.date.timeIntervalSinceReferenceDate
                var line = Path()
                let mid = size.height / 2
                let amplitude = (size.height / 2 - 2) * setupWaveAmplitudeFraction(level: level)
                let width = max(size.width, 1)
                var x: CGFloat = 0
                while x <= width {
                    let angle = Double(x / width) * .pi * 4 + time * 6
                    let y = mid + amplitude * CGFloat(sin(angle))
                    if x == 0 {
                        line.move(to: CGPoint(x: x, y: y))
                    } else {
                        line.addLine(to: CGPoint(x: x, y: y))
                    }
                    x += 2
                }
                canvas.stroke(line, with: .color(SetupDesign.lightBlue), lineWidth: 2)
            }
        }
        .frame(height: 40)
    }
}

/// Step 4 — optional account. Providers, then email, then guest, with the terms
/// line above. Each choice reaches the same sign-in path the login landing
/// screen uses, so every provider completes a real sign-in.
struct SetupAccountStepView: View {
    let model: SetupAccountModel
    /// Provider and email taps land here: the coordinator starts the real sign-in.
    let onProvider: (SetupSignInProvider) -> Void
    let onEmail: () -> Void
    let onGuest: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.onboardingSetupAccountTitle)
                .font(SetupDesign.titleFont)
                .tracking(-0.7)
                .foregroundColor(SetupDesign.body)

            Text(L10n.onboardingSetupAccountIntro)
                .font(SetupDesign.bodyFont)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundColor(SetupDesign.muted)

            SetupQuotePanel(quote: L10n.onboardingSetupAccountQuote)
                .padding(.vertical, 8)

            Text(L10n.onboardingSetupAccountNoAccount)
                .font(SetupDesign.bodyFont)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundColor(SetupDesign.muted)

            Spacer()

            // accounts.md "Sign-in": the agreement line the sign-in screens show, naming the
            // providers this build offers and linking Terms and Privacy. Links open in Safari
            // through the text's own link runs; they take the design's link navy.
            Text(SignInAgreement.text())
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
                .foregroundColor(SetupDesign.muted)
                .tint(SetupDesign.deepBlue)
                .padding(.bottom, 8)

            // The design fills only the first provider; the others use the outlined style.
            // Google disables with its reason when no client ID is configured — like the login
            // landing screen — instead of disappearing from the line-up.
            ForEach(Array(model.providers.enumerated()), id: \.element.rawValue) { index, provider in
                let title = provider == .apple
                    ? L10n.onboardingSetupContinueApple
                    : L10n.onboardingSetupContinueGoogle
                let isEnabled = provider.isEnabled(googleClientId: SetupAccountModel.googleClientId)
                // The reason line is a separate element; the hint attaches it to the button for VoiceOver.
                let hint = provider.unavailableMessage(googleClientId: SetupAccountModel.googleClientId) ?? ""
                if index == 0 {
                    SetupPrimaryButton(title: title) { onProvider(provider) }
                        .disabled(!isEnabled)
                        .opacity(isEnabled ? 1 : 0.5)
                        .accessibilityIdentifier("setup.signin.provider.\(provider.rawValue)")
                        .accessibilityHint(hint)
                } else {
                    SetupProviderButton(title: title) { onProvider(provider) }
                        .disabled(!isEnabled)
                        .opacity(isEnabled ? 1 : 0.5)
                        .accessibilityIdentifier("setup.signin.provider.\(provider.rawValue)")
                        .accessibilityHint(hint)
                }
                if let note = provider.unavailableMessage(googleClientId: SetupAccountModel.googleClientId) {
                    Text(note)
                        .font(SetupDesign.bodyFont)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundColor(SetupDesign.muted)
                }
            }

            SetupProviderButton(title: L10n.onboardingSetupContinueEmail, action: onEmail)
                .accessibilityIdentifier("setup.signin.email")

            SetupQuietButton(title: L10n.onboardingSetupContinueGuest, action: onGuest)
                .accessibilityIdentifier("setup.signin.guest")
                .padding(.top, 8)
                .padding(.bottom, 8)
        }
        .padding(.top, 38)
        .padding(.bottom, 0)
    }
}
