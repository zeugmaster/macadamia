import SwiftUI
import SwiftData
import CashuSwift
import Flow
import CryptoKit
import OSLog

struct MintInfoView: View {
    
    @Bindable var mint: Mint
    var onRemove: () -> Void
    
    @State private var info: CashuSwift.Mint.Info?

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    
    @State private var motd: String?

    @State private var showDeleteConfirmation = false
    @State private var showErrorAlert = false
    @State private var errorMessage = ""

    @ScaledMetric(relativeTo: .title) private var iconSize: CGFloat = 80
    
    @State private var nicknameInput = ""
    
    var body: some View {
        List {
            HStack {
                Spacer()
                ZStack {
                    Circle()
                        .fill(Color.gray.opacity(0.3))
                        .frame(width: iconSize, height: iconSize)
                    Image(systemName: "building.columns")
                        .foregroundColor(.white)
                        .font(.title)
                }
                Spacer()
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .padding(.bottom, 24) 
            if let motd {
                MOTDCell(message: motd, onDismiss: dismissMOTD)
            }
            Section {
                NavigationLink(destination: MintConnectionView(mint: mint)) {
                    TextDescriptionCell(description: String(localized: "Connection address"), text: mint.url.absoluteString)
                }
                if NetworkController.isOnion(mint.url) { TorStatusView() }
                VStack(alignment: .leading) {
                    Text("Nickname")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                    TextField("Enter a nickname...", text: $nicknameInput)
                        .onAppear {
                            nicknameInput = mint.nickName ?? ""
                        }
                        .onSubmit {
                            mint.nickName = nicknameInput
                            try? modelContext.save()
                        }
                }
            } footer: {
                Text("To save a nickname press Return.")
            }
            
            if let info {
                Section {
                    if let version = info.version {
                        TextDescriptionCell(description: String(localized: "Version"), text: version)
                    }
                    if let name = info.name {
                        TextDescriptionCell(description: String(localized: "Name"), text: name)
                    }
                    if let description = info.description {
                        TextDescriptionCell(description: String(localized: "Description"), text: description)
                    }
                }
                if let nuts = info.nuts {
                    Section {
                        MintCapabilityTags(nuts: nuts)
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    // Show confirmation alert
                    showDeleteConfirmation = true
                } label: {
                    HStack {
                        Text("Remove this mint")
                        Spacer()
                        Image(systemName: "trash")
                    }
                }
                // Confirmation alert for deletion
                .alert("Remove Mint", isPresented: $showDeleteConfirmation) {
                    Button("Delete", role: .destructive) {
                        removeMint()
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("Are you sure you want to remove this mint?")
                }
            }
        }
        // Error alert if deletion fails
        .alert("Error", isPresented: $showErrorAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(errorMessage)
        }
        .task {
            // fetch mint info
            info = try? await mint.loadInfo()
            // show MOTD if changed
            await MainActor.run {
                if let motd = info?.motd {
                    if mint.lastDismissedMOTDHash != motd.hashString() {
                        self.motd = motd
                    }
                }
            }
        }
    }

    // Function to delete the mint
    private func removeMint() {
        onRemove()
        dismiss()
    }
    
    private func dismissMOTD() {
        guard let motdValue = info?.motd else {
            return
        }
        mint.lastDismissedMOTDHash = motdValue.hashString()
        withAnimation {
            motd = nil
        }
    }
}

struct MintCapabilityTags: View {
    let nuts: CashuSwift.Mint.Info.Nuts

    var body: some View {
        HFlow {
            Tag(text: String(localized: "Issue"), enabled: !(nuts.nut04?.disabled ?? true))
            Tag(text: String(localized: "Pay"), enabled: !(nuts.nut05?.disabled ?? true))
            Tag(text: String(localized: "Restore"), enabled: {
                if case .bool(true) = nuts.nut09?.supported {
                    return true
                }
                return false
            }())
            Tag(text: String(localized: "P2PK"), enabled: {
                if case .bool(true) = nuts.nut11?.supported {
                    return true
                }
                return false
            }())
            Tag(text: String(localized: "MPP"), enabled: nuts.nut15 != nil)
        }
        .padding(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
    }
}

struct Tag: View {
    var text: String
    var enabled: Bool
    
    var body: some View {
        Text(text)
            .foregroundStyle(enabled ? .black : .white.opacity(0.6))
            .strikethrough(!enabled)
            .padding(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
            .background(enabled ? .white.opacity(0.6) : .white.opacity(0.1))
            .cornerRadius(4)
            .font(.caption)
    }
}

struct MOTDCell: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Text(message)
                .padding()
                .padding(.trailing, 32) // Ensure text doesn't overlap with the "x" button
            Spacer()
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.orange.opacity(0.2))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.orange.opacity(0.6), lineWidth: 2)
                )
        )
        .overlay(
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .foregroundColor(.orange)
                    .padding(8)
            }
            .buttonStyle(.plain),
            alignment: .topTrailing
        )
        .contentShape(Rectangle())
        .onTapGesture {
            // Consume taps on the entire cell to prevent default selection
        }
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}


struct TextDescriptionCell: View {
    var description: String
    var text: String
    
    var body: some View {
        VStack(alignment: .leading) {
            Text(description)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(text)
        }
    }
}

extension String {
    func hashString() -> String? {
        if !self.isEmpty {
            guard let data = self.data(using: .utf8) else {
                return nil
            }
            return String(bytes: SHA256.hash(data: data).bytes)
        } else {
            return nil
        }
    }
}
