//
//  NostrSettingsView.swift
//  macadamia
//
//  Nostr settings: relay management and the payment inbox
//

import SwiftUI
import SwiftData

let defaultRelayURLs = [
    URL(string: "wss://relay.snort.social")!,
    URL(string: "wss://nostr.wine")!,
    URL(string: "wss://nos.lol")!,
    URL(string: "wss://relay.damus.io")!,
]

/// Value-based pushes for Settings → Nostr, registered on the Settings stack. Destination
/// links rebuilt on every relay state change hang the stack when RedeemView is pushed above them.
enum NostrRoute: Hashable {
    case settings, inbox, receiveKeys
    case redeem(NostrMessage)
    case event(Event)
    case payment(NostrMessage, NostrInbox.Status)
}

/// Amber dot on the way to the inbox while a payment waits for the user to redeem or decline it.
/// Always laid out and faded via opacity, so the row never shifts.
struct InboxAttentionDot: View {
    let visible: Bool
    @State private var shown: Bool
    @State private var onScreen = false
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 6

    init(visible: Bool) {
        self.visible = visible
        _shown = State(initialValue: visible)
    }

    var body: some View {
        Circle()
            .fill(.orange)
            .frame(width: size, height: size)
            .opacity(shown ? 1 : 0)
            .accessibilityLabel(Text("Action needed"))
            .accessibilityHidden(!visible)
            .onAppear {
                onScreen = true
                // Changed while covered (handled in the inbox, arrived on another tab):
                // fade once the back or tab transition is over, so the change is seen
                if shown != visible { withAnimation(.easeInOut.delay(0.35)) { shown = visible } }
            }
            .onDisappear { onScreen = false }
            .onChange(of: visible) { _, newValue in
                if onScreen { withAnimation(.easeInOut) { shown = newValue } }
            }
    }
}

struct NostrSettingsView: View {
    @AppStorage("savedURLs") private var savedURLsData: Data = {
        return try! JSONEncoder().encode(defaultRelayURLs)
    }()
    @AppStorage("nostrAutoConnectEnabled") private var autoConnectEnabled: Bool = true

    private var savedURLs: Binding<[URL]> {
        Binding(
            get: { (try? JSONDecoder().decode([URL].self, from: savedURLsData)) ?? defaultRelayURLs },
            set: { newValue in
                savedURLsData = (try? JSONEncoder().encode(newValue)) ?? Data()
            }
        )
    }

    @EnvironmentObject private var nostrService: NostrService
    @Query private var nostrMessages: [NostrMessage]

    var body: some View {
        List {
            Section {
                Toggle("Auto-connect to Relays", isOn: $autoConnectEnabled)
                    .tint(.secondary)

                NavigationLink(destination: Relays(urls: savedURLs)) {
                    HStack {
                        Text("Relays")
                        Spacer()
                        connectionStatusBadge
                    }
                }
            } header: {
                Text("Network")
            } footer: {
                Text("When enabled, the app automatically connects to relays to receive ecash payments via Nostr.")
            }

            Section {
                NavigationLink(value: NostrRoute.inbox) {
                    HStack {
                        Image(systemName: "tray")
                        Text("Inbox")
                        Spacer()
                        InboxAttentionDot(visible: nostrMessages.contains(where: \.awaitsAction))
                    }
                }
            } footer: {
                Text("Payments received via Nostr, their status and the one-time receive keys.")
            }
        }
        .navigationTitle("Nostr")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private var connectionStatusBadge: some View {
        let connected = nostrService.connectionStates.filter { $0.value == .connected }.count
        let total = savedURLs.wrappedValue.count

        HStack(spacing: 4) {
            Circle()
                .fill(connected > 0 ? .green : .gray.opacity(0.5))
                .frame(width: 8, height: 8)
            Text("\(connected)/\(total)")
                .foregroundStyle(.secondary)
        }
    }
}

#Preview {
    NavigationStack {
        NostrSettingsView()
            .environmentObject(NostrService())
    }
}
