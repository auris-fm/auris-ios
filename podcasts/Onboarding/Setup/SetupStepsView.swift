import SwiftUI

/// Step 1 — headset. Checks for an external microphone on its own and shows the name once one
/// connects; without one, "Listen without voice" goes straight to the account step.
struct SetupHeadsetStepView: View {
    @Binding var model: SetupHeadsetModel
    /// The unsupported-language offer. On a phone whose language has no voice support,
    /// step 1 says so in one line and offers the 8 supported languages instead of the
    /// headset check; choosing one writes the choice and starts its download, and the
    /// offer hides so step 1 shows the headset check. "Listen without voice" goes to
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

                Button(L10n.onboardingSetupListenWithoutVoice, action: onListenWithoutVoice)
                    .buttonStyle(.plain)
                    .font(.system(size: 17))
                    .padding(.top, 12)
            } else {
                Text(L10n.onboardingSetupHeadsetTitle)
                    .font(.system(size: 28, weight: .semibold))

                Text(L10n.onboardingSetupHeadsetBody)
                    .font(.system(size: 17))
                    .foregroundColor(.secondary)

                if model.canContinue {
                    Text(ExternalMicrophoneProbe.connectedTitle(for: ExternalMicrophoneProbe.currentRouteInputs))
                        .font(.system(size: 17, weight: .semibold))
                        .padding(.top, 24)
                }

                Spacer()

                if model.canContinue {
                    Button(L10n.onboardingSetupContinue, action: onContinue)
                        .buttonStyle(RoundedButtonStyle(theme: Theme.shared))
                } else {
                    Text(L10n.onboardingSetupHeadsetWaiting)
                        .font(.system(size: 15))
                        .foregroundColor(.secondary)

                    Button(L10n.onboardingSetupListenWithoutVoice, action: onListenWithoutVoice)
                        .buttonStyle(.plain)
                        .font(.system(size: 17))
                        .padding(.top, 12)
                }
            }
        }
        .padding(.top, 32)
        .padding(.bottom, 24)
    }
}

/// Step 2 — microphone. Says what the microphone is used for, then asks the system only on tap.
struct SetupMicrophoneStepView: View {
    @Binding var model: SetupMicrophoneModel
    let onAllowTapped: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.onboardingSetupMicrophoneTitle)
                .font(.system(size: 28, weight: .semibold))

            Text(L10n.onboardingSetupMicrophoneExternal)
            Text(L10n.onboardingSetupMicrophoneOnDevice)
            Text(L10n.onboardingSetupMicrophoneRouter)

            Spacer()

            Button(L10n.onboardingSetupAllowMicrophone, action: onAllowTapped)
                .buttonStyle(RoundedButtonStyle(theme: Theme.shared))
        }
        .font(.system(size: 17))
        .padding(.top, 32)
        .padding(.bottom, 24)
    }
}

/// Step 3 — wake word. A wave while listening, "I heard you" on detection; a miss keeps listening
/// with a hint rather than moving on. "Continue" is the way forward after the name is heard;
/// while the download still runs the screen says so and shows its progress.
struct SetupWakeWordStepView: View {
    @Binding var model: SetupWakeWordModel
    /// The download progress shown after the name is heard (nil when it is done).
    var downloadPercent: Int? = nil
    let onHeard: () -> Void
    let onContinue: () -> Void
    /// Where "capture is actually running" comes from: followed as the voice service appears.
    @State private var listening = SetupWakeWordListening()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.didHearYou ? L10n.onboardingSetupHeardYou : L10n.onboardingSetupWakeTitle)
                .font(.system(size: 28, weight: .semibold))

            Text(L10n.onboardingSetupWakeBody)
                .font(.system(size: 17))
                .foregroundColor(.secondary)

            if model.showsListeningWave {
                SetupListeningWave()
                    .accessibilityIdentifier("setup.wake.wave")
            }

            Text(model.didHearYou ? L10n.onboardingSetupHeardWorks : L10n.onboardingSetupListening)
                .font(.system(size: 17, weight: .semibold))
                .padding(.top, 24)

            if model.didHearYou {
                if let downloadPercent {
                    Text(L10n.onboardingGettingVoiceReady(downloadPercent))
                        .font(.system(size: 15, weight: .semibold))
                }
                Text(L10n.onboardingSetupHeardContinueBody)
                    .font(.system(size: 15))
                    .foregroundColor(.secondary)
            }

            if model.retryHintShown {
                Text(L10n.onboardingSetupWakeHint)
                    .font(.system(size: 15))
                    .foregroundColor(.secondary)
            }

            Spacer()

            if model.didHearYou {
                Button(L10n.onboardingSetupContinue, action: onContinue)
                    .buttonStyle(RoundedButtonStyle(theme: Theme.shared))
                    .accessibilityIdentifier("setup.wake.continue")
            }
        }
        .padding(.top, 32)
        .padding(.bottom, 24)
        // The detector feeds `onHeard` when the bundled wake-word model confirms the name.
        .onReceive(NotificationCenter.default.publisher(for: .onboardingWakeWordHeard)) { _ in
            onHeard()
        }
        // A miss is 8 seconds of active listening with no detection: the model counts only while
        // capture is actually running, not while blocked.
        .onAppear {
            listening.start { running in
                model.captureChanged(running: running)
            }
        }
        .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { _ in
            model.tick()
        }
    }
}

/// The wave step 3 shows while it listens (onboarding.md: "The screen shows a wave while it
/// listens"): a sine line that moves while the wake-word model is listening. It is not drawn once
/// the name is heard — `SetupWakeWordModel.showsListeningWave` takes it away. With Reduce Motion
/// on the wave stays still.
struct SetupListeningWave: View {
    var body: some View {
        TimelineView(.animation(paused: UIAccessibility.isReduceMotionEnabled)) { context in
            Canvas { canvas, size in
                let time = context.date.timeIntervalSinceReferenceDate
                var line = Path()
                let mid = size.height / 2
                let amplitude = size.height / 2 - 2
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
                canvas.stroke(line, with: .color(.primary), lineWidth: 2)
            }
        }
        .frame(height: 40)
        .padding(.top, 12)
    }
}

/// Step 4 — optional account. Providers, then email, then guest, with the terms line above. Each
/// choice reaches the same sign-in path the login landing screen uses, so every provider completes
/// a real sign-in.
struct SetupAccountStepView: View {
    let model: SetupAccountModel
    /// Provider and email taps land here: the coordinator starts the real sign-in.
    let onProvider: (SetupSignInProvider) -> Void
    let onEmail: () -> Void
    let onGuest: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.onboardingSetupAccountTitle)
                .font(.system(size: 28, weight: .semibold))
            Text(L10n.onboardingSetupAccountBody)
                .font(.system(size: 17))
                .foregroundColor(.secondary)

            // accounts.md "Sign-in": the agreement line the sign-in screens show, naming the
            // providers this build offers and linking Terms and Privacy. Links open in Safari
            // through the text's own link runs.
            Text(SignInAgreement.text())
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .padding(.top, 16)

            Spacer()

            ForEach(model.providers, id: \.rawValue) { provider in
                Button {
                    onProvider(provider)
                } label: {
                    Text(provider == .apple ? L10n.onboardingSetupContinueApple : L10n.onboardingSetupContinueGoogle)
                        .font(.system(size: 17, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color(uiColor: .secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("setup.signin.provider.\(provider.rawValue)")
            }

            Button(action: onEmail) {
                Text(L10n.onboardingSetupContinueEmail)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("setup.signin.email")

            Button(action: onGuest) {
                Text(L10n.onboardingSetupContinueGuest)
                    .font(.system(size: 17))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("setup.signin.guest")
        }
        .padding(.top, 32)
        .padding(.bottom, 24)
    }
}
