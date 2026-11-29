import CashuSwift
import SwiftData
import SwiftUI

struct MintManagerView: View {
    
    enum RefreshState {
        case idle
        case loading
        case success
        case failure
    }
    
    @Environment(\.modelContext) private var modelContext
    
    @Query(filter: #Predicate<Wallet> { wallet in
        wallet.active == true
    }) private var wallets: [Wallet]
    
    @Query private var mints: [Mint]
    
    @Query(animation: .default) private var allProofs: [Proof]
    
    @State private var balanceStrings = [UUID: String?]()
    @State private var refreshStates = [UUID: RefreshState]()
    
    @State private var newMintURLString = ""
    @State private var addingTask: Task<Void, Never>?
    @State private var pendingConnection: MintConnections.Change?
    @State private var openedMint: Mint?
    @State private var showAlert: Bool = false
    @State private var currentAlert: AlertDetail?

    var activeWallet: Wallet? {
        wallets.first
    }
    
    var sortedMintsOfActiveWallet: [Mint] {
        mints.filter({ $0.wallet == activeWallet && $0.hidden == false})
             .sorted(by: { $0.userIndex ?? 0 < $1.userIndex ?? 0})
    }

    var body: some View {
        NavigationStack {
            if let _ = activeWallet {
                Form {
                    if !mints.isEmpty {
                        Section {
                            ForEach(sortedMintsOfActiveWallet) { mint in
                                NavigationLink(destination: MintInfoView(mint: mint, onRemove: {
                                    sortedMintsOfActiveWallet.setHidden(true, for: mint)
                                    try? modelContext.save()
                                    if let activeWallet { MintListBackup.publishCurrentList(for: activeWallet) }
                                })) {
                                    MintInfoRowView(mint: mint,
                                                    amountDisplayString: balanceStrings[mint.mintID] ?? nil,
                                                    refreshState: refreshStates[mint.mintID] ?? .idle)
                                    .lineLimit(1)
                                }
                            }
                            .onMove { source, destination in
                                var m = sortedMintsOfActiveWallet
                                m.move(fromOffsets: source, toOffset: destination)
                                for (index, mint) in m.enumerated() {
                                    mint.userIndex = index
                                }
                                
                                do {
                                    try modelContext.save()
                                } catch {
                                    print("Error saving order: \(error)")
                                }
                            }
                        } footer: {
                            Text("""
                                 Hold and drag to change the order. The first mint will be \
                                 the default selected across the application.
                                 """)
                        }
                    }
                    Section {
                        NavigationLink(destination: BalancerView()) {
                            HStack {
                                Image(systemName: "scale.3d")
                                    .imageScale(.small)
                                Text("Distribute")
                                Text("BETA")
                                    .font(.caption)
                                    .padding(3)
                                    .foregroundStyle(.white)
                                    .background(RoundedRectangle(cornerRadius: 5).stroke(.white, lineWidth: 1))
                                    .opacity(0.7)
                            }
                        }
                        NavigationLink(destination: SwapView()) {
                            HStack {
                                Image(systemName: "arrow.down.left.arrow.up.right")
                                    .imageScale(.small)
                                Text("Transfer")
                            }
                        }
                    } footer: {
                        Text("""
                             An inter-mint transfer allows you to move an amount of ecash from \
                             one trusted mint to another via the Lightning Network.
                             """)
                    }
                    .disabled(sortedMintsOfActiveWallet.count < 2)
                    Section {
                        NavigationLink(value: MintDiscovery.Route()) {
                            HStack {
                                Image(systemName: "sparkle.magnifyingglass")
                                    .imageScale(.small)
                                Text("Discover Mints")
                            }
                        }
                        TextField("Add new Mint URL...", text: $newMintURLString)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .keyboardType(.URL)
                            .onSubmit {
                                addMint(urlString: newMintURLString)
                            }
                            .disabled(addingTask != nil || pendingConnection != nil)
                        if addingTask != nil {
                            HStack {
                                ProgressView("Checking mint…")
                                Spacer()
                                Button("Cancel") { addingTask?.cancel() }
                            }
                        }
                        if let change = pendingConnection {
                            MintConnectionConfirmation(change: change) { useAddress in
                                do {
                                    try change.apply(in: modelContext, useNewAddress: useAddress)
                                    pendingConnection = nil
                                    finishAdding(change.mint)
                                } catch { displayAlert(alert: AlertDetail(with: error)) }
                            }
                        }
                    } footer: {
                        Text("""
                             Enter a URL to add a new mint to the wallet, hit Return to save. 
                             """)
                    }
                    .onTapGesture(count: 3) {
                        addMint(urlString: "https://testmint.macadamia.cash")
                        addMint(urlString: "https://testnut.cashu.space")
                    }
                }
                .refreshable {
                    await refreshAllMints()
                }
                // Value links let the stack own the pushed views, so re-renders of this list can't rebuild or pop them.
                .navigationDestination(for: MintDiscovery.Route.self) { _ in MintDiscovery() }
                .navigationDestination(item: $openedMint) { mint in
                    MintInfoView(mint: mint, onRemove: {
                        sortedMintsOfActiveWallet.setHidden(true, for: mint)
                        try? modelContext.save()
                        if let activeWallet { MintListBackup.publishCurrentList(for: activeWallet) }
                    })
                }
                .navigationTitle("Mints")
                .alert(isPresented: $showAlert) {
                    Alert(
                        title: Text(currentAlert?.title ?? "Error"),
                        message: Text(currentAlert?.alertDescription ?? "An unknown error occurred"),
                        dismissButton: .default(Text("OK"))
                    )
                }
                .onAppear {
                    calculateBalanceStrings()
                    reIndex()
                }
            } else {
                Text("No wallet initialized yet.")
            }
        }
    }
    
    func calculateBalanceStrings() {
        balanceStrings = activeWallet!.mints.reduce(into: [UUID: String?]()) { result, mint in
            let proofsOfMint = allProofs.filter({ $0.mint == mint && $0.state == .valid })
            let sumsByUnit = proofsOfMint.reduce(into: [Unit: Int]()) { result, proof in
                result[proof.currencyUnit, default: 0] += proof.amount
            }
            // Sort with sat pinned first, the rest alphabetical by code —
            // same convention as BalanceCarousel / ProofListView grouping.
            let ordered = sumsByUnit.sorted { lhs, rhs in
                if lhs.key == .sat { return true }
                if rhs.key == .sat { return false }
                return lhs.key.currencyCode < rhs.key.currencyCode
            }
            // Use `amountDisplayString` so fiat sums render with their
            // proper minor-unit precision (e.g. $12.34 instead of "1234 USD").
            result[mint.mintID] = ordered.isEmpty ? nil : ordered.map { (unit, amount) in
                amountDisplayString(amount, unit: unit)
            }.joined(separator: " | ")
        }
    }
    
    func proofsForMint(_ mint: Mint) -> [Proof] {
        return allProofs.filter { proof in
            proof.mint == mint && proof.state == .valid
        }
    }

    func addMint(urlString: String) {
        guard let activeWallet, addingTask == nil, pendingConnection == nil else {
            return
        }
        
        guard let url = URL.fromUserInput(urlString), url.host != nil else {
            logger.warning("user tried to add an invalid URL: \(urlString)")
            displayAlert(alert: AlertDetail(title: String(localized: "Invalid URL"),
                                            description: String(localized: """
                                                         Please enter a valid URL. \
                                                         If no protocol is specified, public addresses use HTTPS and onion addresses use HTTP through Tor.
                                                         """)))
            return
        }
        
        addingTask = Task {
            defer { addingTask = nil }
            do {
                switch try await MintConnections.prepare(url: url, wallet: activeWallet, in: modelContext) {
                case .ready(let mint): finishAdding(mint)
                case .change(let change): pendingConnection = change
                }
            } catch {
                guard !Task.isCancelled else { return }
                logger.error("could not add mint due to error \(error)")
                displayAlert(alert: AlertDetail(with: error))
            }
        }
    }

    private func finishAdding(_ mint: Mint) {
        newMintURLString = ""
        openedMint = mint
        if let activeWallet { MintListBackup.publishCurrentList(for: activeWallet) }
    }

    // fixes wrong indexing
    private func reIndex() {
        var current = 0
        for mint in sortedMintsOfActiveWallet {
            mint.userIndex = current
            current += 1
        }
    }
    
    @MainActor
    private func refreshAllMints() async {
        logger.info("refreshing all mints...")
        
        for mint in sortedMintsOfActiveWallet {
            refreshStates[mint.mintID] = .loading
        }
        
        for mint in sortedMintsOfActiveWallet {
            do {
                let updatedMint = try await CashuSwift.loadMint(url: mint.url, session: try await NetworkController.shared.session(for: mint.url))
                
                mint.mergeKeysets(updatedMint.keysets)
                
                _ = try await mint.loadInfo(invalidateCache: true)
                logger.info("successfully refreshed mint: \(mint.url.absoluteString)")
                refreshStates[mint.mintID] = .success
            } catch {
                logger.warning("failed to refresh mint \(mint.url.absoluteString): \(error)")
                refreshStates[mint.mintID] = .failure
            }
        }
        
        try? modelContext.save()

        if let activeWallet { MintListBackup.publishCurrentList(for: activeWallet) }

        // Clear states after delay
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        for mint in sortedMintsOfActiveWallet {
            withAnimation {
                refreshStates[mint.mintID] = .idle
            }
        }
    }
    
    private func displayAlert(alert: AlertDetail) {
        currentAlert = alert
        showAlert = true
    }
    
}

struct MintInfoRowView: View {
    let mint: Mint
    let amountDisplayString: String?
    let refreshState: MintManagerView.RefreshState

    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 44

    var body: some View {
        HStack {
            ZStack {
                Color.gray.opacity(0.3)
                Image(systemName: "building.columns")
                    .foregroundColor(.white)
                
                if refreshState == .success {
                    Circle()
                        .stroke(Color.green, lineWidth: 4)
                        .transition(.opacity)
                }
                
                if refreshState == .failure {
                    Circle()
                        .stroke(Color.red, lineWidth: 4)
                        .transition(.opacity)
                }
                
                if refreshState == .loading {
                    Circle()
                        .stroke(Color.blue, lineWidth: 2)
                        .opacity(0.7)
                }
            }
            .frame(width: iconSize, height: iconSize)
            .clipShape(Circle())
            .animation(.easeInOut(duration: 0.3), value: refreshState)

            VStack(alignment: .leading) {
                Text(mint.nickName ?? mint.url.host(percentEncoded: false) ?? mint.url.absoluteString)
                    .bold()
                    .dynamicTypeSize(.xLarge)
                    .truncationMode(.middle)
                if let amountDisplayString {
                    AmountView(text: amountDisplayString)
                        .foregroundStyle(.gray)
                } else {
                    Text("No Balance")
                        .foregroundStyle(.gray)
                }
            }
        }
    }
}
