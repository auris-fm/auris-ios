import Foundation
import Combine
import PocketCastsUtils

/// Drives the conversation card: it moves to the next item on its own every few seconds
/// and loops; tapping a tab shows that item and stops the cycling (spec step 2).
///
/// The driver task runs for the model's lifetime and only advances while `isCycling`;
/// `pause()`/`select(_:)` just clear the flag, so no parked work is ever cancelled.
final class ConversationCardModel: ObservableObject {
    @Published private(set) var currentTab: OnboardingConversationTab
    /// False once the user tapped a tab (or the screen went away): the card then stays put.
    @Published private(set) var isCycling = true
    /// Sticky: once the user tapped a tab, the cycling never resumes — not on re-appear
    /// either (spec: tapping a tab stops the cycling).
    private var userSelected = false

    /// Injectable for tests; production advances every 4 seconds.
    private let advanceIntervalNanos: UInt64
    private let sleep: (UInt64) async throws -> Void
    private var driver: Task<Void, Never>?
    /// Guards driver startup; mutated on the main actor only.
    private var driverStarted = false

    init(initialTab: OnboardingConversationTab = .ask,
         advanceIntervalNanos: UInt64 = 4_000_000_000,
         sleep: @escaping (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.currentTab = initialTab
        self.advanceIntervalNanos = advanceIntervalNanos
        self.sleep = sleep
    }

    deinit {
        driver?.cancel()
    }

    func start() {
        isCycling = !userSelected
        guard !driverStarted else { return }
        driverStarted = true
        driver = Task { [weak self] in
            while !Task.isCancelled {
                // Re-bind each pass: a strong capture here would keep the model alive
                // forever (deinit could then never cancel this driver).
                guard let self else { return }
                do {
                    try await self.sleep(self.advanceIntervalNanos)
                } catch {
                    return // cancelled mid-sleep (model torn down)
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.isCycling else { return }
                    self.advance()
                }
            }
        }
    }

    /// Tapping a tab shows that item and stops the cycling — permanently, including
    /// when the screen appears again.
    func select(_ tab: OnboardingConversationTab) {
        userSelected = true
        isCycling = false
        currentTab = tab
    }

    /// The screen went away; the driver task stays parked and advances nothing.
    func pause() {
        isCycling = false
    }

    private func advance() {
        let all = OnboardingConversationTab.allCases
        guard let index = all.firstIndex(of: currentTab) else { return }
        currentTab = all[(index + 1) % all.count]
    }
}
