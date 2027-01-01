import SwiftUI

struct VoiceControlSettingsView: View {
    @ObservedObject var service: VoiceControlService
    // The onboarding rows must re-render as the launch download progresses; reading the
    // shared status through the body alone never subscribes to its @Published state.
    @ObservedObject private var onboardingStatus = OnboardingDownloadStatus.shared
    /// A fresh id per ask: re-setting it re-runs the `translationTask` and re-presents Apple's
    /// download sheet ("Needs <language> translation" → the button opens the sheet again).
    @State private var translationRequest: UUID?

    var body: some View {
        List {
            // Layout mirrors Android's Voice Control screen:
            // enable switch, model readiness, one plain status line, then the sharing section.
            Section {
                Toggle(isOn: Binding(
                    get: { service.gatePosture.setup.enabledByUser.isAllowed },
                    set: { enabled in
                        service.setUserEnabled(enabled)
                    }
                )) {
                    Text(L10n.voiceControlEnable)
                }
            } footer: {
                Text(L10n.voiceControlEnableFooter)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section {
                onboardingStatusRows()
                if case .blocked(let reason) = service.gatePosture.setup.modelsReady,
                   reason == TranslationModel.notInstalledReason {
                    translationRow()
                }
                statusRow(label: L10n.voiceControlWakeWordModel, value: readinessText(service.gatePosture.setup.modelsReady))
                // iOS exposes one combined readiness condition for the speech stack; there is no
                // separate published backend flag, so this reports the condition the app actually
                // gates on rather than inventing a second source.
                statusRow(label: L10n.voiceControlSpeechRecognitionModel, value: readinessText(service.gatePosture.setup.modelsReady))
            }

            // A plain status line, not a diagnostics block. iOS-specific wording: there is no
            // microphone-isolation requirement on this platform, so Android's "a headset or earbud
            // microphone is required" is deliberately not reproduced here — it would state
            // something false about this build.
            Section {
                statusRow(label: L10n.voiceControlStatus, value: voiceControlStatusText(posture: service.gatePosture, isListening: service.isListening))
            }

            // The sharing rows embed as PLAIN sections in this single List (reviewer on
            // b61af2897: no nested List). The host owns ONE account model for the screen
            // lifetime via @StateObject, so a service refresh cannot replace in-flight
            // operation/status state with a freshly constructed model.
            VoiceSharingSectionHost(localModel: service.voiceSharingLifetime?.settingsModel)
        }
        .navigationTitle(L10n.voiceSharingAccountTitle)
        .background {
            if #available(iOS 18.0, *), let request = translationRequest {
                TranslationModelSheetHost(languageCode: VoiceLanguages.current(), request: request) {
                    translationRequest = nil
                    service.translationModelChanged()
                }
            }
        }
    }

    /// "Needs <language> translation" with a button that opens Apple's download sheet again; the
    /// voice gate stays closed (modelsReady blocked) until the model is installed.
    private func translationRow() -> some View {
        HStack {
            Text(L10n.onboardingNeedsTranslation(
                TranslationModel.displayName(for: VoiceLanguages.current())
            ))
            Spacer()
            Button(L10n.onboardingRetry) { translationRequest = UUID() }
        }
    }

    private func readinessText(_ condition: GateCondition) -> String {
        condition.isAllowed ? L10n.onboardingVoiceReady : L10n.onboardingVoiceNotReady
    }

    /// The launch download's live state. Free space gets an explicit ask with a Retry;
    /// failures offer Retry; progress shows one overall percentage.
    @ViewBuilder
    private func onboardingStatusRows() -> some View {
        switch onboardingStatus.state {
        case .downloading:
            statusRow(label: Text(L10n.onboardingGettingVoiceReady(onboardingStatus.percent)), value: "")
        case .needsFreeSpace(let needed):
            let size = ByteCountFormatter.string(fromByteCount: Int64(needed), countStyle: .file)
            HStack {
                Text(L10n.onboardingNeedsFreeSpace(size))
                Spacer()
                Button(L10n.onboardingRetry) { onboardingStatus.retry() }
            }
        case .failed:
            HStack {
                Text(L10n.onboardingDownloadFailed)
                Spacer()
                Button(L10n.onboardingRetry) { onboardingStatus.retry() }
            }
        default:
            EmptyView()
        }
    }

    private func statusRow(label: String, value: String) -> some View {
        statusRow(label: Text(label), value: value)
    }

    private func statusRow(label: Text, value: String) -> some View {
        statusRow(label: label, valueText: Text(value))
    }

    private func statusRow(label: Text, valueText: Text) -> some View {
        HStack {
            label
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            valueText
                .font(.caption)
        }
    }

}


/// The settings status mapping (voice-control-core.md "Settings show current status"): the
/// blocked-condition detail, active while capture actually runs, otherwise Off.
func voiceControlStatusText(posture: GatePosture, isListening: Bool) -> String {
        // Per the spec's settings status mapping:
        // Check specific blocked conditions with per-field detail
        if posture.offReason == .setupNotReady {
            if case .blocked = posture.setup.modelsReady {
                return L10n.voiceControlStatusBlockedModelDownload
            }
            if case .blocked = posture.setup.enabledByUser {
                return L10n.voiceControlStatusDisabledInSettings
            }
            return L10n.voiceControlStatusBlockedSetup
        }
        if posture.offReason == .conflictBlocking {
            if case .blocked = posture.conflicts.notOnCall {
                return L10n.voiceControlStatusBlockedPhoneCall
            }
            if case .blocked = posture.conflicts.otherAppPlaying {
                return L10n.voiceControlStatusBlockedOtherApp
            }
            if case .blocked = posture.conflicts.batteryOk {
                return L10n.voiceControlStatusBlockedLowPower
            }
            if case .blocked = posture.conflicts.notCasting {
                return L10n.voiceControlStatusBlockedAirplay
            }
            // `NotYieldingMic` has no status of its own (voice-control-core.md): the request
            // lasts only while Help & feedback is open, so the row behind the sheet reads as
            // if voice control were off — capture is not running — and returns to its usual
            // status when the sheet closes.
            if case .blocked = posture.conflicts.notYieldingMic {
                return L10n.off
            }
            return L10n.voiceControlStatusBlocked
        }
        if posture.offReason == .noContext {
            return L10n.voiceControlStatusInactive
        }
        if posture.offReason == .noMicrophone {
            return L10n.voiceControlStatusNoMicrophone
        }
        if posture.offReason == .exposedMicrophone {
            return L10n.voiceControlStatusBuiltInMicrophone
        }
        // "Active" requires actual capture: the posture stays `listening` whenever the route is
        // eligible, including when a start failed, so eligibility alone must not read as listening.
        if isListening, posture.listeningMode == .continuous {
            return L10n.voiceControlStatusActiveGrace
        }
        if isListening, posture.listeningMode == .wakeWord {
            return L10n.voiceControlStatusActiveWakeWord
        }
        return L10n.off
    }

/// Owns the sharing account model for the lifetime of the Voice Control screen and renders the
/// sharing rows as plain sections (no List of its own) inside the screen's single List.
/// Ordinary Voice Control settings still open and work signed out.
@MainActor
struct VoiceSharingSectionHost: View {
    @StateObject private var account: VoiceSharingAccountModel
    private let localModel: VoiceSharingSettingsModel?

    init(localModel: VoiceSharingSettingsModel?) {
        self.localModel = localModel
        // No configured origin ⇒ a never-yielding credential: the client exists so the screen
        // composes, but every server action fails closed (token -> nil) exactly as signed out.
        // purgeLocal is nil unless a local settings model exists — the closure must return a
        // NON-optional DeleteResult.
        let tokenProvider = CloudTokenProviderRouter.voiceSharingProvider() ?? NeverTokenProvider()
        _account = StateObject(wrappedValue: VoiceSharingAccountModel(
            client: VoiceSharingAccountClient(tokenProvider: tokenProvider),
            disclosureVersion: VoiceSharingDisclosure.productionVersion,
            purgeLocal: localModel.map { model in
                { await model.deletePendingRecordingsOnThisDevice() }
            }))
    }


    var body: some View {
        // The sharing sections show in every build: the
        // compile-time surface switch is gone. Consent and server-side eligibility still
        // gate everything inside them.
        VoiceSharingAccountSections(
            accountModel: account,
            localModel: localModel,
            originatingSession: account.accountActionSession)
    }


}



/// Credential source that never yields a token: composes the sharing client when no Auris origin
/// is configured so the screen still renders, while every server action fails closed.
private struct NeverTokenProvider: CloudTokenProviding {
    func token() async -> String? { nil }
    func handleUnauthorized(rejectedToken: String?) async {}
}
