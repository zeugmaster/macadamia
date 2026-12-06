import SwiftData
import SwiftUI

/// Stays on screen after a change: this view is pushed by a destination link in a List,
/// where reading `dismiss` can spin the main thread (see MintManagerView navigation notes).
struct MintConnectionView: View {
    let mint: Mint
    @Environment(\.modelContext) private var modelContext
    @State private var address = ""
    @State private var advertised: [URL] = []
    @State private var task: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var showAlert = false
    @State private var currentAlert: AlertDetail?

    private var addresses: [URL] {
        (mint.connectionAddresses + advertised).reduce(into: []) { result, url in
            if !result.contains(where: { $0.matches(url) }) { result.append(url) }
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(addresses, id: \.absoluteString) { url in
                    Button { choose(url) } label: {
                        HStack {
                            Text(url.absoluteString).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            if mint.url.matches(url) { Image(systemName: "checkmark") }
                        }
                        .foregroundStyle(.primary)
                    }
                    .disabled(task != nil)
                    .accessibilityLabel(url.absoluteString)
                    .accessibilityValue(mint.url.matches(url) ? String(localized: "Selected") : "")
                }
            }
            Section {
                TextField("Enter another address…", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(task != nil)
                    .onSubmit {
                        guard let url = URL.fromUserInput(address) else {
                            errorMessage = NetworkController.Error.invalidURL.localizedDescription
                            return
                        }
                        choose(url)
                    }
                if task != nil {
                    HStack {
                        ProgressView("Checking address…")
                        Spacer()
                        Button("Cancel") { task?.cancel() }
                    }
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.secondary)
                    Button("Retry") {
                        if let url = URL.fromUserInput(address) { choose(url) }
                    }
                }
            } footer: {
                Text("Changing the address keeps your balance and history. Onion addresses always connect through Tor.")
            }
        }
        .navigationTitle("Connection address")
        .navigationBarTitleDisplayMode(.inline)
        .alertView(isPresented: $showAlert, currentAlert: currentAlert)
        .task {
            guard let info = try? await mint.loadInfo() else { return }
            advertised = (info.urls ?? []).compactMap { value in
                guard let url = URL(string: value),
                      (try? NetworkController.route(for: url, torOnly: NetworkController.shared.torOnly)) != nil else { return nil }
                return url
            }
        }
        .onDisappear { task?.cancel() }
    }

    private func choose(_ url: URL) {
        guard let wallet = mint.wallet, task == nil else { return }
        address = url.absoluteString
        errorMessage = nil
        task = Task {
            defer { task = nil }
            do {
                switch try await MintConnections.prepare(url: url, wallet: wallet, in: modelContext, replacing: mint) {
                case .ready: address = ""
                case .change(let change):
                    currentAlert = AlertDetail(title: String(localized: "Change connection address?"),
                        description: String(localized: "Use this address for future connections? Your balance and history stay together.")
                            + "\n\n" + change.address.absoluteString,
                        primaryButton: AlertButton(title: String(localized: "Use this address"), action: { apply(change, useNewAddress: true) }),
                        secondaryButton: AlertButton(title: String(localized: "Keep current address"), action: { apply(change, useNewAddress: false) }))
                    showAlert = true
                }
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func apply(_ change: MintConnections.Change, useNewAddress: Bool) {
        do {
            try change.apply(in: modelContext, useNewAddress: useNewAddress)
            address = ""
            if let wallet = mint.wallet { MintListBackup.publishCurrentList(for: wallet) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
