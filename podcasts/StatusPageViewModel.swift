import SwiftUI
import PocketCastsServer
import PocketCastsUtils

class StatusPageViewModel: ObservableObject {
    @Published var running = false

    @Published var hasRun = false

    class Service: Identifiable {
        let title: String
        let description: String
        let failureMessage: String
        let urls: [String]
        let customTest: (() -> Bool)?
        var status: Result = .idle

        init(title: String, description: String, failureMessage: String, urls: [String] = [], customTest: (() -> Bool)? = nil) {
            self.title = title
            self.description = description
            self.failureMessage = failureMessage
            self.urls = urls
            self.customTest = customTest
        }

        enum Result {
            case success, failure, running, idle
        }
    }

    var checks = [
        Service(
            title: L10n.settingsStatusInternet,
            description: L10n.settingsStatusInternetDescription,
            failureMessage: L10n.settingsStatusInternetFailureMessage
        ),
        Service(
            title: L10n.settingsStatusExpensiveNetwork,
            description: L10n.settingsStatusExpensiveNetworkDescription,
            failureMessage: L10n.settingsStatusExpensiveNetworkFailureMessage,
            customTest: {
                NetworkUtils.shared.isConnectedToUnexpensiveConnection()
            }
        ),
        Service(
            title: L10n.settingsStatusAccountService,
            description: L10n.settingsStatusAccountServiceDescription,
            failureMessage: L10n.settingsStatusServiceAdBlockerHelpSingularDevice(URL(string: ServerConstants.Urls.api())?.host ?? "api.auris.fm"),
            urls: [ServerConstants.Urls.api() + "healthz"]
        )
    ]

    private lazy var networkUtils = NetworkUtils.shared

    @MainActor
    func run() {
        running = true

        Task {
            for service in checks {
                service.status = .running

                if networkUtils.isConnected() {
                    await test(service: service)
                } else {
                    service.status = .failure
                }

                // Force UI to update after a service is checked
                objectWillChange.send()
            }

            running = false
            hasRun = true
        }
    }

    @MainActor
    private func test(service: Service) async {
        if let customTest = service.customTest {
            service.status = customTest() ? .success : .failure
        } else if service.urls.isEmpty {
            service.status = .success
        } else {
            var responseCodes = [Int?]()

            for url in service.urls {
                if let url = URL(string: url) {
                    let status = await url.requestHTTPStatus()
                    responseCodes.append(status)
                }
            }

            // If any response code is different from 200, it's a failure
            service.status = responseCodes.contains(where: { $0 != 200 }) ? .failure : .success
        }
    }
}

private extension URL {
    func requestHTTPStatus() async -> Int? {
        let response = try? await URLSession.shared.data(from: self).1 as? HTTPURLResponse
        return response?.statusCode
    }
}
