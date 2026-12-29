import SwiftUI
import SwiftData
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Query private var nostrMessages: [NostrMessage]
    
    let sourceRepoURL = URL(string: "https://github.com/zeugmaster/macadamia")!
    let mailURL = URL(string: "mailto:contact@macadamia.cash")!
    let faqURL = URL(string: "https://macadamia.cash/faq")!
    
    @State private var hiddenMenuShowing: Bool = false
    @State private var showReleaseNotes: Bool = false
    @State private var nostrPath: [NostrRoute] = []

    var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"
        return String(localized: "Version \(version) (\(build))")
    }

    var body: some View {
        NavigationStack(path: $nostrPath) {
            List {
                Section {
                    NavigationLink(destination: MnemonicView()) { Text("Seed Phrase") }
                    NavigationLink(destination: RestoreView()) { Text("Restore") }
                    NavigationLink(destination: PublicKeyView()) { Text("Show Locking Key") }
                } header: {
                    Text("Cashu")
                }
                
                Section {
                    NavigationLink(value: NostrRoute.settings) {
                        HStack {
                            Text("Inbox & Relays")
                            Spacer()
                            InboxAttentionDot(visible: nostrMessages.contains(where: \.awaitsAction))
                        }
                    }
                } header: {
                    Text("Nostr")
                }
                
                Section {
                    NavigationLink("Network", destination: TorSettingsView())
                } header: {
                    Text("Privacy")
                }

                if hiddenMenuShowing {
                    Section {
                        NavigationLink(destination: WalletInfoListView()) { Text("Wallets") }
                    } header: {
                        Text("Debugging")
                    }
                }
                
                Section {
                    NavigationLink(destination: CurrencySelectionView()) {
                        HStack {
                            Text("Fiat Currency")
                            Spacer()
                            Text(appState.preferredConversionUnit.displayName)
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text("Display")
                }
                Section {
                    NavigationLink("About this Release", destination: ReleaseNoteView())
                    Button {
                        if UIApplication.shared.canOpenURL(sourceRepoURL) {
                            UIApplication.shared.open(sourceRepoURL)
                        }
                    } label: {
                        HStack {
                            Text("View source on GitHub")
                            Spacer()
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        if UIApplication.shared.canOpenURL(faqURL) {
                            UIApplication.shared.open(faqURL)
                        }
                    } label: {
                        HStack {
                            Text("Open FAQ")
                            Spacer()
                            Image(systemName: "globe")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        if UIApplication.shared.canOpenURL(mailURL) {
                            UIApplication.shared.open(mailURL)
                        }
                    } label: {
                        HStack {
                            Text("Contact the developer")
                            Spacer()
                            Image(systemName: "envelope")
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Information")
                } footer: {
                    VStack {
                        Text("macadamia, \(appVersion)")
                        Text("Privacy is a human right.")
                            .padding(4)
                    }
                    .font(.system(size: 16)) // Adjust the size as needed
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding()
                    .onTapGesture(count: 3, perform: {
                        withAnimation {
                            hiddenMenuShowing.toggle()
                        }
                    })
                }
                .toolbar(.visible, for: .tabBar)
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(horizontalSizeClass == .regular ? .inline : .automatic)
            .navigationDestination(for: NostrRoute.self) { route in
                switch route {
                case .settings: NostrSettingsView()
                case .inbox: NostrInbox()
                case .receiveKeys: NostrKeyListView()
                case .event(let event): ReceiveEventSummary(event: event)
                case .payment(let message, let status): NostrPaymentDetail(message: message, status: status)
                case .redeem(let message):
                    RedeemView(tokenString: message.tokenString ?? "") {
                        // Kept in the database so relay replays stay ignored; the inbox shows it as declined
                        if message.outcome != .declined {
                            Button {
                                message.outcome = .declined
                                try? message.modelContext?.save()
                                if nostrPath.last == route { nostrPath.removeLast() }
                            } label: {
                                HStack {
                                    Spacer()
                                    Image(systemName: "trash")
                                    Text("Decline")
                                    Spacer()
                                }
                                .fontWeight(.semibold)
                                .foregroundStyle(.red)
                            }
                        }
                    } onSuccess: {
                        message.outcome = .redeemed
                        try? message.modelContext?.save()
                    }
                    // RedeemView leaves via dismissToRoot after success: back to the inbox,
                    // unless the user already left this screen
                    .environment(\.dismissToRoot, DismissToRootAction({ @MainActor in
                        if nostrPath.last == route { nostrPath.removeLast() }
                    }))
                }
            }
        }
        .readableContentMargins()
    }
}

#Preview {
    SettingsView()
        .environmentObject(AppState(preview: true, preferredUnit: .usd))
}
