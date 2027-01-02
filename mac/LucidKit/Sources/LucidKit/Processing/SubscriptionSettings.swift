import SwiftUI

struct SubscriptionSettings: View {
    let host: SubscriptionHost
    @State private var origin = ""
    @State private var token = ""
    @State private var automatic = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Subscription processing", systemImage: "waveform.and.mic")
                .font(.title2.bold())
            Text(
                "Only uploads marked Route B use this Mac. Lucid sends their audio, keyframes and public marks to Codex first, then Antigravity Gemini if Codex is unavailable."
            )
            .fixedSize(horizontal: false, vertical: true)
            if !host.connected && !host.busy {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("Worker address")
                        TextField("https://…workers.dev", text: $origin)
                    }
                    GridRow {
                        Text("Host token")
                        SecureField("Not the owner token", text: $token)
                    }
                }
                Text(
                    "Lucid saves the token in your login Keychain. After each update, choose Always Allow when macOS asks to reconnect without further prompts. Disconnect removes the token."
                )
                .foregroundStyle(.secondary)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                Toggle("Pick up automatically after uploads", isOn: $automatic)
            } else if !host.origin.isEmpty {
                Text(host.origin).lineLimit(1).truncationMode(.middle)
                if host.connected {
                    Text(host.automatic ? "Automatic pickup every 30 seconds" : "Manual pickup only")
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack(alignment: .top) {
                if host.busy { ProgressView().controlSize(.small) }
                Text(host.status).fixedSize(horizontal: false, vertical: true)
            }
            if !host.busy && host.restoreFailed {
                HStack {
                    Button("Retry Connection") { host.resume() }
                    Button("Disconnect") { Task { await host.disconnect() } }
                }
            }
            HStack {
                if !host.origin.isEmpty {
                    Button("Disconnect") { Task { await host.disconnect() } }
                    if host.connected {
                        Button("Pick Up Next Job") { host.pickUp() }.disabled(host.busy)
                    }
                } else if !host.busy {
                    if host.removalFailed { Button("Retry Removal") { Task { await host.disconnect() } } }
                    Button("Connect This Mac") {
                        host.connect(origin: origin, token: token, automatic: automatic)
                        token = ""
                    }
                    .disabled(origin.isEmpty || token.isEmpty)
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}
