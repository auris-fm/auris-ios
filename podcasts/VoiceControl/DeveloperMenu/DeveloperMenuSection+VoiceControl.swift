import SwiftUI

extension DeveloperMenuSection {
    /// Auris-specific: entry point into the Voice Control settings screen.
    static var voiceControl: DeveloperMenuSection {
        DeveloperMenuSection(title: "Voice Control", items: [
            .custom("Voice Control") {
                VoiceControlMenuEntry()
            }
        ])
    }
}

private struct VoiceControlMenuEntry: View {
    var body: some View {
        if let service = VoiceControlService.shared {
            NavigationLink {
                VoiceControlSettingsView(service: service)
                    .navigationTitle("Voice Control")
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                Text("Voice Control")
            }
        } else {
            HStack {
                Text("Voice Control")
                    .foregroundColor(.secondary)
                Spacer()
                Text("Feature flag disabled")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}
