import SwiftData
import SwiftUI
import OSLog
import MarkdownUI

let logger = Logger(subsystem: "macadamia Wallet", category: "Interface & Database")

@main
struct macadamiaApp: App {
    
    @StateObject private var appState = AppState.shared
    @StateObject private var nostrService = NostrService()

    @Environment(\.scenePhase) private var scenePhase
    @State private var wasInBackground = false

    init() {
        TorRuntime.shared.install()
    }

    var body: some Scene {
        WindowGroup {
            if let error = DatabaseManager.shared.loadError {
                DatabaseErrorView(error: error)
            } else {
                ContentView()
                    .environmentObject(appState)
                    .environmentObject(nostrService)
                    .markdownImageProvider(WalletMarkdownImages())
                    .markdownInlineImageProvider(WalletMarkdownImages())
                    .onChange(of: scenePhase, initial: true) { _, phase in
                        if phase == .background {
                            TorRuntime.shared.suspend()
                            wasInBackground = true
                        }
                        if phase == .active {
                            TorRuntime.shared.resume()
                            // iOS may have dropped the sockets while suspended. Brief trips through
                            // .inactive (Control Center, notifications) leave them intact.
                            if wasInBackground, nostrService.hasRelayPool { nostrService.reconnect() }
                            wasInBackground = false
                            nostrService.processInbox()
                        }
                    }
            }
        }
        .modelContainer(DatabaseManager.shared.container)
    }
}
