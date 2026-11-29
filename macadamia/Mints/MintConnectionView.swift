import SwiftData
import SwiftUI

struct MintConnectionConfirmation: View {
    let change: MintConnections.Change
    let complete: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(change.mint.displayName) is already in your wallet")
                .font(.headline)
            Text("Use this address for future connections? Your balance and history stay together.")
                .foregroundStyle(.secondary)
            Text(change.address.absoluteString)
                .font(.footnote)
                .textSelection(.enabled)
            Button("Use this address") { complete(true) }
            Button("Keep current address") { complete(false) }
        }
        .buttonStyle(.borderless)
    }
}

struct MintConnectionView: View {
    let mint: Mint
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var advertised: [URL] = []
    @State private var task: Task<Void, Never>?
    @State private var pending: MintConnections.Change?
    @State private var errorMessage: String?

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
                    .disabled(task != nil || pending != nil)
                    .accessibilityLabel(url.absoluteString)
                    .accessibilityValue(mint.url.matches(url) ? String(localized: "Selected") : "")
                }
            }
            Section {
                TextField("Enter another address…", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(task != nil || pending != nil)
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
                if let pending {
                    MintConnectionConfirmation(change: pending) { useAddress in
                        do {
                            if useAddress {
                                try pending.apply(in: modelContext)
                                if let wallet = mint.wallet { MintListBackup.publishCurrentList(for: wallet) }
                            }
                            dismiss()
                        } catch {
                            self.pending = nil
                            errorMessage = error.localizedDescription
                        }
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
        guard let wallet = mint.wallet, task == nil, pending == nil else { return }
        address = url.absoluteString
        errorMessage = nil
        task = Task {
            defer { task = nil }
            do {
                switch try await MintConnections.prepare(url: url, wallet: wallet, in: modelContext, replacing: mint) {
                case .ready: dismiss()
                case .change(let change): pending = change
                }
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }
}
