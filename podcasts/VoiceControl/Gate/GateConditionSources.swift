import UIKit
import AVFoundation
import Combine
import PocketCastsUtils

protocol GateConditionSource {
    var current: GateCondition { get }
    var publisher: AnyPublisher<GateCondition, Never> { get }
}

class BatteryConditionSource: GateConditionSource {
    var current: GateCondition {
        ProcessInfo.processInfo.isLowPowerModeEnabled
            ? .blocked(reason: "low_power_mode")
            : .allowed
    }

    var publisher: AnyPublisher<GateCondition, Never> {
        NotificationCenter.default
            .publisher(for: .NSProcessInfoPowerStateDidChange)
            // Hop at the source: this feeds `$conflicts`, which the gate chain reads
            // on main. Without it the write happens on the posting thread.
            .receive(on: DispatchQueue.main)
            .map { _ in self.current }
            .eraseToAnyPublisher()
    }
}

class CastingConditionSource: GateConditionSource {
    var current: GateCondition {
        let isMirroring = AVAudioSession.sharedInstance().currentRoute.outputs
            .contains { $0.portType == .airPlay }
        return isMirroring ? .blocked(reason: "airplay_mirroring") : .allowed
    }

    var publisher: AnyPublisher<GateCondition, Never> {
        NotificationCenter.default
            .publisher(for: AVAudioSession.routeChangeNotification)
            // Same notification the route monitor receives, and it also feeds
            // `$conflicts` — so it needs the same source hop, or one producer of the
            // gate chain would still publish off main.
            .receive(on: DispatchQueue.main)
            .map { _ in self.current }
            .eraseToAnyPublisher()
    }
}

class OtherAppPlayingConditionSource: GateConditionSource {
    var current: GateCondition {
        AVAudioSession.sharedInstance().isOtherAudioPlaying
            ? .blocked(reason: "other_app_playing")
            : .allowed
    }

    var publisher: AnyPublisher<GateCondition, Never> {
        Publishers.Merge(
            NotificationCenter.default
                .publisher(for: AVAudioSession.silenceSecondaryAudioHintNotification),
            NotificationCenter.default
                .publisher(for: AVAudioSession.routeChangeNotification)
        )
        .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
        .map { [weak self] _ in self?.current ?? .unknown(reason: "uninitialized") }
        .eraseToAnyPublisher()
    }
}

class ForegroundConditionSource: GateConditionSource {
    private let gracePeriodSignal: GracePeriodSignal

    init(gracePeriodSignal: GracePeriodSignal) {
        self.gracePeriodSignal = gracePeriodSignal
    }

    var current: GateCondition {
        UIApplication.shared.applicationState == .active ? .allowed : .blocked(reason: "backgrounded")
    }

    var publisher: AnyPublisher<GateCondition, Never> {
        NotificationCenter.default
            .publisher(for: UIApplication.didBecomeActiveNotification)
            .handleEvents(receiveOutput: { [weak self] _ in
                self?.gracePeriodSignal.onAppForegrounded()
            })
            .merge(with: NotificationCenter.default
                .publisher(for: UIApplication.willResignActiveNotification)
                .handleEvents(receiveOutput: { [weak self] _ in
                    self?.gracePeriodSignal.onAppBackgrounded()
                })
            )
            .map { _ in self.current }
            .eraseToAnyPublisher()
    }
}

/// Publishes whether an ELIGIBLE playback context exists (an episode loaded — playing or paused).
/// Not a hold, and not a grace window: the owning spec allows context only from real sources.
struct PlaybackContextConditionSource {
    let publisher: AnyPublisher<Bool, Never>

    /// The PRODUCTION publisher: re-samples the REAL provider on real playback events (track
    /// change = episode loaded/cleared; playback ended). Assembly and controls share this one
    /// construction so the tested path is the shipped path.
    static func production(provider: @escaping () -> Bool) -> PlaybackContextConditionSource {
        PlaybackContextConditionSource(
            publisher: Publishers.Merge(
                NotificationCenter.default.publisher(for: Constants.Notifications.playbackTrackChanged).map { _ in () },
                NotificationCenter.default.publisher(for: Constants.Notifications.playbackEnded).map { _ in () }
            )
            .map { _ in provider() }
            .prepend(provider())
            .removeDuplicates()
            .eraseToAnyPublisher()
        )
    }
}

class LiveConditionMonitor: ObservableObject {
    /// The user's Voice Control enable choice survives relaunch (reviewer on 4b2f60468: a settings
    /// switch must not silently re-enable after restart). Default is ENABLED only for a user who
    /// has never expressed a preference; an explicit off is persisted and restored.
    static let userEnabledDefaultsKey = "VoiceControl.UserEnabled"

    /// The stored enable choice, in the one place that reads it: anything else that needs the
    /// answer (setup's "no voice") asks here rather than repeating the key and its default.
    static func storedUserEnabled(in defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: userEnabledDefaultsKey) as? Bool) ?? true
    }

    @Published var setup: GateSetup = .resolved(
        enabledByUser: LiveConditionMonitor.storedUserEnabled() ? .allowed : .blocked(reason: "user_disabled"),
        deviceSupported: .allowed,
        // Start UNKNOWN = blocked: readiness is a REPORT from the async
        // router task, not an assumption. Starting `.allowed` let the gate
        // reach `.listening(wakeWord)` and open the microphone during
        // onboarding, before any model existed, until the first
        // `voiceNotReady` flipped it (see GateConditionSourcesTests).
        modelsReady: .blocked(reason: "models_unchecked"),
        setupListening: .finished
    ) {
        didSet {
            // A direct assignment of the conditions is a new report too (controls drive them
            // this way): keep the raw readiness in step so a later setup-rule change resolves
            // around it instead of reverting it. The step-3 exception is not a report — it only
            // masks a blocked one — so it is not taken as one.
            guard setup.modelsReady != oldValue.modelsReady,
                  !(setupListening.allowsListeningBeforeModels && setup.modelsReady.isAllowed) else { return }
            modelsCondition = setup.modelsReady
        }
    }

    /// What first-run setup allows the microphone right now: `SetupAllowsListening` and the
    /// step-3 `ModelsReady` exception. `.finished` until told otherwise — the gate's own
    /// conditions then decide, as they did before onboarding had a rule.
    @Published private(set) var setupListening: SetupListening = .finished

    /// The readiness the service last reported — `setup.modelsReady` is this with the onboarding
    /// rule applied.
    private var modelsCondition: GateCondition = .blocked(reason: "models_unchecked")

    /// The UNMASKED readiness: `setup.modelsReady` shows `.allowed` on step 3 of setup even
    /// while the download is still going (the step-3 exception masks the blocked condition so
    /// listening can start). Consumers that must distinguish "the models really finished" from
    /// "setup merely permits listening" — `VoiceControlService.modelsBecameReady()`'s no-op
    /// guard — read this, not the masked one.
    var rawModelsReady: GateCondition { modelsCondition }
    @Published var conflicts: GateConflicts = .init(
        notOnCall: .allowed,
        notCasting: .allowed,
        batteryOk: .allowed,
        otherAppPlaying: .allowed
    )
    @Published var context: GateContext = .appInForeground

    private let batterySource = BatteryConditionSource()
    private let castingSource = CastingConditionSource()
    private let otherAppPlayingSource = OtherAppPlayingConditionSource()
    private let foregroundSource: ForegroundConditionSource
    /// Kept for the context-loss retirement path: the gate resolving to `.none` retires the
    /// grace window through the signal (no separate lifecycle notification exists for it).
    private let gracePeriodSignal: GracePeriodSignal
    private let playbackContextSource: PlaybackContextConditionSource?

    private var cancellables = Set<AnyCancellable>()

    /// The owning core spec: the gate context comes from ACTUAL foreground OR a current ELIGIBLE
    /// playback context (an episode loaded, playing or paused) — nothing else. A cloud/grace hold
    /// is NEITHER: it must not manufacture foreground, or capture would stay allowed after the
    /// last genuine context is gone (spec 3893cd55; the same grace-as-context defect Android
    /// removed). Foreground loss is therefore preserved only while an independent playback
    /// context still allows capture.
    static func resolveContext(foregroundAllowed: Bool, playbackContextAvailable: Bool) -> GateContext {
        if foregroundAllowed && playbackContextAvailable { return .both }
        if playbackContextAvailable { return .playbackActive }
        if foregroundAllowed { return .appInForeground }
        return .none
    }

    /// The screen-owned mic yield request (`MicYieldRequest`, voice-control-core.md
    /// `NotYieldingMic`): while Help & feedback is open the conflicts rule blocks and the
    /// mic is released to keyboard dictation.
    private let micYieldRequest: MicYieldRequest

    init(gracePeriodSignal: GracePeriodSignal,
         playbackContextPublisher: AnyPublisher<Bool, Never>? = nil,
         setupListening: SetupListening = .finished,
         micYieldRequest: MicYieldRequest = .shared) {
        self.micYieldRequest = micYieldRequest
        self.foregroundSource = ForegroundConditionSource(gracePeriodSignal: gracePeriodSignal)
        self.gracePeriodSignal = gracePeriodSignal
        self.playbackContextSource = playbackContextPublisher.map { PlaybackContextConditionSource(publisher: $0) }
        self.setupListening = setupListening
        self.modelsCondition = setup.modelsReady
        self.setup = .resolved(
            enabledByUser: setup.enabledByUser,
            deviceSupported: setup.deviceSupported,
            modelsReady: modelsCondition,
            setupListening: setupListening
        )
        bind()
    }

    private func bind() {
        // No call-condition source: the CXCallObserver-based one never emitted (nothing posts
        // its change event), so `notOnCall` is permanently `.allowed` and the `.onCall` off
        // reason was unreachable. Deleted per monthly review; restoring a call check means
        // wiring a real observer and re-introducing the case.
        micYieldRequest.$open
            .sink { [weak self] open in
                guard let self else { return }
                FileLog.shared.addMessage("[VoicePipeline] MicYield: \(open)")
                self.conflicts = GateConflicts(
                    notOnCall: self.conflicts.notOnCall,
                    notCasting: self.conflicts.notCasting,
                    batteryOk: self.conflicts.batteryOk,
                    otherAppPlaying: self.conflicts.otherAppPlaying,
                    notYieldingMic: open ? .blocked(reason: "NotYieldingMic") : .allowed
                )
            }
            .store(in: &cancellables)

        batterySource.publisher
            .sink { [weak self] in
                guard let self else { return }
                FileLog.shared.addMessage("[VoicePipeline] Battery: \($0)")
                self.conflicts = GateConflicts(
                    notOnCall: self.conflicts.notOnCall,
                    notCasting: self.conflicts.notCasting,
                    batteryOk: $0,
                    otherAppPlaying: self.conflicts.otherAppPlaying
                )
            }
            .store(in: &cancellables)

        castingSource.publisher
            .sink { [weak self] in
                guard let self else { return }
                FileLog.shared.addMessage("[VoicePipeline] Casting: \($0)")
                self.conflicts = GateConflicts(
                    notOnCall: self.conflicts.notOnCall,
                    notCasting: $0,
                    batteryOk: self.conflicts.batteryOk,
                    otherAppPlaying: self.conflicts.otherAppPlaying
                )
            }
            .store(in: &cancellables)

        otherAppPlayingSource.publisher
            .sink { [weak self] in
                guard let self else { return }
                FileLog.shared.addMessage("[VoicePipeline] OtherAppPlaying: \($0)")
                self.conflicts = GateConflicts(
                    notOnCall: self.conflicts.notOnCall,
                    notCasting: self.conflicts.notCasting,
                    batteryOk: self.conflicts.batteryOk,
                    otherAppPlaying: $0
                )
            }
            .store(in: &cancellables)

        // Context = actual foreground OR an eligible playback context. The playback publisher is
        // merged so a context change (episode loaded/cleared, paused or playing) refreshes the
        // gate — a hold must never be the source.
        let playbackPublisher = playbackContextSource?.publisher
            ?? Just(false).eraseToAnyPublisher()
        Publishers.CombineLatest(
            foregroundSource.publisher,
            playbackPublisher
        )
        .map { foregroundCondition, playbackAvailable in
            Self.resolveContext(foregroundAllowed: foregroundCondition.isAllowed,
                                playbackContextAvailable: playbackAvailable)
        }
        .removeDuplicates()
        .sink(receiveValue: { [weak self] newContext in
            FileLog.shared.addMessage("[VoicePipeline] Context: \(newContext)")
            self?.context = newContext
        })
        .store(in: &cancellables)

        // The LAST genuine context is gone while the foreground is already lost (reviewer
        // 0c546ce5 item 2): the playback publisher tells the signal directly, so backgrounding
        // that was preserved under a playback context retires when that context disappears —
        // no separate lifecycle notification exists for it. The signal judges the foreground
        // itself; a loss while foreground holds is not a retirement.
        playbackPublisher
            .sink { [weak self] available in
                self?.gracePeriodSignal.onPlaybackContextChanged(available)
            }
            .store(in: &cancellables)

        // Setup moving (a step change, setup finishing) re-reads the setup rule, and so does a
        // sign-in or sign-out: setup is never presented to a signed-in user, so their stored
        // step must not keep `SetupAllowsListening` blocked. The flow writes its defaults on
        // main and posts from there; hop at the source anyway, like every other producer of the
        // gate chain.
        NotificationCenter.default
            .publisher(for: .onboardingSetupChanged)
            .merge(with: NotificationCenter.default.publisher(for: .userLoginDidChange))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateSetupListening(SetupListening.current())
            }
            .store(in: &cancellables)
    }

    /// Re-samples every conflict from its live source and republishes, so a
    /// condition whose CHANGE no notification reports (another app's audio
    /// starting or stopping over our non-interrupting session, a low-power
    /// toggle the power notification missed) is still re-evaluated by the
    /// backstop tick. CombineLatest re-emits on any input publish, so this
    /// runs the whole gate with fresh samples.
    func recheck() {
        conflicts = GateConflicts(
            notOnCall: conflicts.notOnCall,
            notCasting: castingSource.current,
            batteryOk: batterySource.current,
            otherAppPlaying: otherAppPlayingSource.current
        )
    }

    func updateModelsReady(_ condition: GateCondition) {
        FileLog.shared.addMessage("[VoicePipeline] ModelsReady: \(condition)")
        modelsCondition = condition
        republishSetup()
    }

    func updateUserEnabled(_ enabled: Bool) {
        FileLog.shared.addMessage("[VoicePipeline] UserEnabled: \(enabled)")
        UserDefaults.standard.set(enabled, forKey: Self.userEnabledDefaultsKey)
        setup = .resolved(
            enabledByUser: enabled ? .allowed : .blocked(reason: "user_disabled"),
            deviceSupported: setup.deviceSupported,
            modelsReady: modelsCondition,
            setupListening: setupListening
        )
    }

    /// Setup moved (a step change, or setup finished): re-read what it allows.
    func updateSetupListening(_ listening: SetupListening) {
        guard listening != setupListening else { return }
        if listening.allowsListening != setupListening.allowsListening
            || listening.allowsListeningBeforeModels != setupListening.allowsListeningBeforeModels {
            FileLog.shared.addMessage("[VoicePipeline] SetupAllowsListening: \(listening)")
        }
        setupListening = listening
        republishSetup()
    }

    private func republishSetup() {
        setup = .resolved(
            enabledByUser: setup.enabledByUser,
            deviceSupported: setup.deviceSupported,
            modelsReady: modelsCondition,
            setupListening: setupListening
        )
    }
}
