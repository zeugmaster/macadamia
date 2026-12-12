//
//  NostrService.swift
//  macadamia
//
//  Simplified for wallet-specific nostr key management
//

import SwiftUI
import SwiftData
import NostrSDK
import Combine
import OSLog
import CashuSwift


// MARK: - NostrService

fileprivate let nostrLogger = Logger(subsystem: "macadamia", category: "NostrService")

enum NostrServiceError: Error {
    case noKeypairAvailable
    case invalidRecipientPubkey
    case encryptionFailed
    case eventCreationFailed
    case decryptionFailed
}

class NostrService: ObservableObject, EventCreating, MetadataCoding {
    
    enum ConnectionState {
        case noneConnected, partiallyConnected(Int), allConnected(Int)
    }
    
    // MARK: - Reactive Properties (In-Memory)
    
    @Published var connectionStates = [URL: Relay.State]()
    @Published var isListeningForMessages = false
    /// Set the first time a stored payment fails to redeem, for the wallet screen to present.
    @Published var inboxAlert: AlertDetail?
    @Published private(set) var relayURLs: [URL] = []
    
    var aggregateConnectionState: ConnectionState {
        let connected = connectionStates.filter({ $0.value == .connected }).count
        let all = connectionStates.count
        if connected == 0 {
            return .noneConnected
        } else if connected == all {
            return .allConnected(all)
        } else {
            return .partiallyConnected(connected)
        }
    }
    
    private var relayPool: RelayPool?
    private var connectionTasks = [URL: Task<Void, Never>]()
    private var retryDelays = [URL: TimeInterval]()
    private var policyObserver: AnyCancellable?
    private var messageSubscriptionId: String?
    private var relayCancellables = [URL: AnyCancellable]()
    private var eventsCancellable: AnyCancellable?
    private var isProcessingInbox = false
    private var inboxNeedsAnotherPass = false

    /// Whether a relay pool currently exists (regardless of per-relay connection state).
    var hasRelayPool: Bool { relayPool != nil }
    
    @AppStorage("savedURLs") private var savedURLsData: Data = {
        return try! JSONEncoder().encode(defaultRelayURLs)
    }()
    
    private var savedURLs: [URL] {
        get {
            (try? JSONDecoder().decode([URL].self, from: savedURLsData)) ?? defaultRelayURLs
        }
        set {
            savedURLsData = (try? JSONEncoder().encode(newValue)) ?? Data()
            relayURLs = newValue
        }
    }
    
    @MainActor
    init() {
        policyObserver = NotificationCenter.default.publisher(for: NetworkController.policyChanged)
            .sink { [weak self] _ in
                Task { @MainActor in
                    if self?.relayPool != nil { self?.reconnect() }
                }
            }
        // Initialize relayURLs from persisted data
        relayURLs = savedURLs
    }
    
    /// Starts the relay pool, or, if it exists, immediately replaces every relay that is
    /// not connected or connecting. Call before anything that needs Nostr.
    @MainActor
    func connect() {
        if relayPool == nil {
            relayPool = RelayPool()
            relayURLs = savedURLs
            savedURLs.forEach { startRelay($0) }
            return
        }
        for url in savedURLs {
            switch connectionStates[url] {
            case .connected, .connecting: continue
            default: startRelay(url)
            }
        }
    }

    /// Builds a fresh `Relay` for `url`, replacing any old one. A relay whose socket failed
    /// (e.g. killed while the app was suspended) never recovers, so it is always rebuilt.
    @MainActor
    private func startRelay(_ url: URL, after delay: TimeInterval = 0) {
        guard let pool = relayPool else { return }
        connectionTasks[url]?.cancel()
        relayCancellables[url] = nil
        pool.removeRelay(withURL: url)
        connectionTasks[url] = Task { @MainActor [weak self, weak pool] in
            do {
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                self?.connectionStates[url] = .connecting
                let session = try await NetworkController.shared.session(for: url)
                try Task.checkCancellation()
                guard let self, let pool, relayPool === pool else { return }
                let relay = try Relay(url: url, session: session)
                subscribeToRelayState(relay)
                pool.add(relay: relay)
            } catch {
                guard !Task.isCancelled, let self else { return }
                connectionStates[url] = .error(error)
                scheduleRetry(url)
            }
        }
    }

    /// Retries a dropped relay after 2 s, doubling up to 60 s. Reset once it connects.
    @MainActor
    private func scheduleRetry(_ url: URL) {
        let delay = min(retryDelays[url, default: 1] * 2, 60)
        retryDelays[url] = delay
        nostrLogger.info("Relay \(url) dropped, retrying in \(delay)s")
        startRelay(url, after: delay)
    }

    /// Subscribes to state changes for a single relay
    @MainActor
    private func subscribeToRelayState(_ relay: Relay) {
        nostrLogger.info("Setting up state observer for relay: \(relay.url)")

        relayCancellables[relay.url] = relay.$state
            .dropFirst() // the initial .notConnected before the pool connects it
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newState in
                guard let self else { return }
                MainActor.assumeIsolated {
                    nostrLogger.info("Relay \(relay.url) state changed to: \(String(describing: newState))")
                    self.connectionStates[relay.url] = newState
                    switch newState {
                    case .connected:
                        self.retryDelays[relay.url] = nil
                        self.checkAndStartListening()
                    case .notConnected, .error:
                        self.scheduleRetry(relay.url)
                    case .connecting:
                        break
                    }
                }
            }
    }
    
    // MARK: - Dynamic Relay Management
    
    /// Adds a relay URL to the pool and persists the change
    @MainActor
    func addRelay(_ url: URL) {
        guard !savedURLs.contains(url) else {
            nostrLogger.info("Relay \(url) already exists, skipping")
            return
        }
        
        // Update persisted list
        var urls = savedURLs
        urls.append(url)
        savedURLs = urls
        
        nostrLogger.info("Added relay \(url) to saved list")
        
        // Reconnect to apply changes if pool exists
        if relayPool != nil {
            reconnect()
        }
    }
    
    /// Removes a relay URL from the pool and persists the change
    @MainActor
    func removeRelay(_ url: URL) {
        // Update persisted list
        var urls = savedURLs
        urls.removeAll { $0 == url }
        savedURLs = urls
        
        // Clean up connection state for removed relay
        connectionStates.removeValue(forKey: url)
        relayCancellables.removeValue(forKey: url)
        
        nostrLogger.info("Removed relay \(url) from saved list")
        
        // Reconnect to apply changes if pool exists
        if relayPool != nil {
            reconnect()
        }
    }
    
    /// Returns the connection state for a specific relay URL
    func connectionState(for url: URL) -> Relay.State? {
        connectionStates[url]
    }
    
    /// Starts listening as relays connect, including slower Tor connections.
    private func checkAndStartListening() {
        let connectedCount = connectionStates.filter { $0.value == .connected }.count
        let totalCount = connectionStates.count
        
        nostrLogger.info("Connected relays: \(connectedCount)/\(totalCount)")
        
        // If already listening, resubscribe to catch newly connected relays
        if isListeningForMessages {
            nostrLogger.info("Already listening, resubscribing to include newly connected relays")
            Task { @MainActor in
                await resubscribeToAllRelays()
            }
            return
        }
        
        // An unavailable Tor relay must not hold up a connected public relay.
        if connectedCount > 0 {
            nostrLogger.info("Enough relays connected, starting message listener")
            Task { @MainActor in
                await startListeningForEcashMessages()
            }
        }
    }
    
    /// Resubscribes to all connected relays (for when new relays connect after the initial
    /// subscription, or when the set of receive keys changed)
    @MainActor
    private func resubscribeToAllRelays() async {
        guard let relayPool = relayPool,
              let existingSubscriptionId = messageSubscriptionId else {
            return
        }

        // Close existing subscription
        relayPool.closeSubscription(with: existingSubscriptionId)

        // Create new subscription from the current key set
        guard let filter = currentGiftWrapFilter() else {
            nostrLogger.info("No active receive keys left, stopping message listener")
            messageSubscriptionId = nil
            isListeningForMessages = false
            return
        }

        let newSubscriptionId = relayPool.subscribe(with: filter)
        messageSubscriptionId = newSubscriptionId

        nostrLogger.info("Resubscribed with new subscription id: \(newSubscriptionId)")
    }
    
    @MainActor func disconnect() {
        connectionTasks.values.forEach { $0.cancel() }
        connectionTasks.removeAll()
        retryDelays.removeAll()
        // Stop observing first, so the intentional disconnect doesn't schedule retries
        relayCancellables.removeAll()
        stopListeningForEcashMessages()
        relayPool?.disconnect()
        relayPool = nil
        eventsCancellable = nil
        connectionStates.removeAll()
        nostrLogger.info("Disconnected from relays")
    }
    
    /// Reconnects with the current relay list (useful after modifying relays while disconnected)
    @MainActor
    func reconnect() {
        disconnect()
        connect()
    }

    /// Idempotent entry point for "the set of receive keys changed": starts, updates,
    /// or stops the gift-wrap subscription to match the database.
    @MainActor
    func refreshSubscriptions() {
        let keys = activeReceiveKeys()

        if keys.isEmpty {
            stopListeningForEcashMessages()
            return
        }

        let hadPool = relayPool != nil
        connect() // starts the pool, or replaces relays whose sockets failed
        // A new pool subscribes once its relays report .connected
        guard hadPool else { return }

        if isListeningForMessages {
            Task { @MainActor in
                await resubscribeToAllRelays()
            }
        } else {
            checkAndStartListening()
        }
    }
    
    /// Sends a NIP-17 direct message signed by a throwaway keypair
    /// - Parameters:
    ///   - receiverNpub: The receiver's public key in npub, nprofile (bech32) or hex format
    ///   - message: The message content to send
    /// - Throws: NostrServiceError if keypair generation, recipient parsing, or event creation fails
    @MainActor
    func sendNIP17(to receiverNpub: String, message: String) async throws {
        // A fresh random sender key per message: the recipient only needs the ecash
        // payload, and an ephemeral identity avoids linking payments to each other.
        guard let keypair = Keypair() else {
            nostrLogger.error("Failed to generate throwaway sender keypair")
            throw NostrServiceError.noKeypairAvailable
        }
        
        // Parse receiver's public key (supports npub and nprofile)
        let recipientPublicKey: PublicKey
        let normalized = receiverNpub.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if normalized.lowercased().hasPrefix("npub") {
            guard let pubkey = PublicKey(npub: normalized) else {
                nostrLogger.error("Failed to parse npub")
                throw NostrServiceError.invalidRecipientPubkey
            }
            recipientPublicKey = pubkey
        } else if normalized.lowercased().hasPrefix("nprofile") {
            // Extract pubkey from nprofile
            guard let metadata = try? decodedMetadata(from: normalized),
                  let pubkeyHex = metadata.pubkey,
                  let pubkey = PublicKey(hex: pubkeyHex) else {
                nostrLogger.error("Failed to parse nprofile")
                throw NostrServiceError.invalidRecipientPubkey
            }
            recipientPublicKey = pubkey
        } else if normalized.count == 64 {
            // Try as hex public key
            guard let pubkey = PublicKey(hex: normalized) else {
                nostrLogger.error("Failed to parse hex public key")
                throw NostrServiceError.invalidRecipientPubkey
            }
            recipientPublicKey = pubkey
        } else {
            nostrLogger.error("Invalid recipient format")
            throw NostrServiceError.invalidRecipientPubkey
        }
        
        // Build the direct message event
        let dmBuilder = DirectMessageEvent.Builder()
        dmBuilder.content(message)
        dmBuilder.appendTags(NostrSDK.Tag(name: TagName.pubkey.rawValue, value: recipientPublicKey.hex))
        
        let directMessageEvent = dmBuilder.build(pubkey: keypair.publicKey)
        
        // Gift wrap the direct message
        guard let giftWrapEvent = try? giftWrap(
            withDirectMessageEvent: directMessageEvent,
            toRecipient: recipientPublicKey,
            signedBy: keypair
        ) else {
            nostrLogger.error("Failed to create gift wrap")
            throw NostrServiceError.encryptionFailed
        }
        
        // Publish to relays
        guard let relayPool = relayPool else {
            nostrLogger.error("RelayPool not initialized")
            throw NostrServiceError.eventCreationFailed
        }
        
        relayPool.publishEvent(giftWrapEvent)
        
        nostrLogger.info("Successfully published NIP-17 DM to relays")
    }
    
    // MARK: - Receiving Messages
    
    /// Starts listening for incoming NIP-17 direct messages containing ecash tokens
    @MainActor
    func startListeningForEcashMessages() async {
        guard !isListeningForMessages else {
            nostrLogger.debug("Already listening for ecash messages")
            return
        }

        guard let relayPool = relayPool else {
            nostrLogger.error("Cannot start listening: relay pool not initialized")
            return
        }

        // NIP-17: Gift wrap events are kind 1059, addressed to a receive key via p tag
        guard let filter = currentGiftWrapFilter() else {
            nostrLogger.debug("No active receive keys, not starting message listener")
            return
        }

        isListeningForMessages = true

        // Set up the event listener once per pool lifecycle, FIRST before subscribing
        if eventsCancellable == nil {
            eventsCancellable = relayPool.events
                .sink { [weak self] relayEvent in
                    guard let self = self else { return }
                    nostrLogger.debug("📩 Received relay event, kind: \(relayEvent.event.kind.rawValue)")
                    Task { @MainActor in
                        await self.handleIncomingEvent(relayEvent.event)
                    }
                }
            nostrLogger.info("Event listener set up")
        }

        // Subscribe to the filter
        let subscriptionId = relayPool.subscribe(with: filter)
        messageSubscriptionId = subscriptionId

        nostrLogger.info("Subscribed to gift wrap events with subscription id: \(subscriptionId)")
    }
    
    /// Stops listening for incoming messages
    @MainActor
    func stopListeningForEcashMessages() {
        guard isListeningForMessages else { return }
        
        if let subscriptionId = messageSubscriptionId {
            relayPool?.closeSubscription(with: subscriptionId)
            messageSubscriptionId = nil
            nostrLogger.info("Closed message subscription")
        }
        
        isListeningForMessages = false
    }
    
    /// Handles an incoming event from a relay
    @MainActor
    private func handleIncomingEvent(_ event: NostrEvent) async {
        nostrLogger.debug("Received event kind: \(event.kind.rawValue), id: \(event.id), type: \(type(of: event))")

        // Check if this is a gift wrap event (kind 1059)
        guard event.kind == .giftWrap else {
            nostrLogger.debug("Event \(event.id) is not a gift wrap (kind \(event.kind.rawValue))")
            return
        }

        // Cast to GiftWrapEvent - NostrSDK should return the correct subtype for kind 1059
        guard let giftWrapEvent = event as? GiftWrapEvent else {
            nostrLogger.error("Failed to cast event to GiftWrapEvent (type: \(type(of: event)))")
            return
        }

        let keys = activeReceiveKeys()
        guard !keys.isEmpty else {
            nostrLogger.warning("Cannot handle event: no active receive keys")
            return
        }

        // Route to the addressed key via the gift wrap's "p" tag, falling back to
        // trying every active key when the tag doesn't match any of them
        let referencedPubkeys = Set(giftWrapEvent.referencedPubkeys)
        var candidates = keys.filter { referencedPubkeys.contains($0.publicKeyHex) }
        if candidates.isEmpty { candidates = keys }

        var unsealed: (rumor: NostrEvent, key: ReceiveKey)?
        for key in candidates {
            if let rumor = try? giftWrapEvent.unsealedRumor(using: key.keypair.privateKey) {
                unsealed = (rumor, key)
                break
            }
        }

        guard let (unwrappedEvent, matchedKey) = unsealed else {
            nostrLogger.warning("Failed to unwrap gift wrap event \(event.id) - might not be for us or decryption failed")
            return
        }

        nostrLogger.debug("Successfully unwrapped gift wrap event \(event.id), content length: \(unwrappedEvent.content.count)")

        let rumorID = unwrappedEvent.id
        let context = DatabaseManager.shared.container.mainContext
        let descriptor = FetchDescriptor<NostrMessage>(predicate: #Predicate<NostrMessage> { $0.messageID == rumorID })
        let existing = try? context.fetch(descriptor).first
        // Finished rows are skipped, unless they predate the inbox and still need their token stored
        if let existing, existing.outcome.isTerminal, existing.tokenString != nil {
            nostrLogger.debug("Message \(rumorID) already processed (\(existing.outcome.rawValue)), skipping")
            return
        }

        guard let payload = decodePaymentRequestPayload(unwrappedEvent.content) else {
            // Never log message content: DMs can carry multi-kilobyte token text
            nostrLogger.warning("Message \(rumorID) does not contain a valid PaymentRequestPayload (content length: \(unwrappedEvent.content.count))")
            return
        }
        let token = payload.toToken()
        // V4 cannot encode legacy keyset IDs
        guard let tokenString = (try? token.serialize(to: .V4)) ?? (try? token.serialize(to: .V3)) else {
            nostrLogger.error("Could not serialize the token of message \(rumorID)")
            return
        }

        if let existing {
            if existing.tokenString == nil { existing.tokenString = tokenString }
        } else {
            let pubkey = matchedKey.publicKeyHex
            let keyDescriptor = FetchDescriptor<NostrKeypair>(predicate: #Predicate<NostrKeypair> { $0.publicKeyHex == pubkey })
            context.insert(NostrMessage(messageID: rumorID,
                                        outcome: .received,
                                        keypair: try? context.fetch(keyDescriptor).first,
                                        tokenString: tokenString))
            nostrLogger.info("Stored new ecash message \(rumorID)")
        }
        do {
            try context.save()
        } catch {
            nostrLogger.error("Failed to save nostr message \(rumorID): \(error)")
        }
        processInbox()
    }

    // MARK: - Inbox Processing

    /// Redeems every stored, unfinished message of the active wallet, one at a time. Calls
    /// made while a pass is running (relay replays, foregrounding) queue one more pass, so a
    /// message is never attempted twice at once.
    @MainActor
    func processInbox() {
        guard !isProcessingInbox else {
            inboxNeedsAnotherPass = true
            return
        }
        isProcessingInbox = true
        Task { @MainActor in
            repeat {
                inboxNeedsAnotherPass = false
                for message in unfinishedMessages() {
                    await redeem(message)
                }
            } while inboxNeedsAnotherPass
            isProcessingInbox = false
        }
    }

    @MainActor
    private func unfinishedMessages() -> [NostrMessage] {
        guard let walletID = activeWallet()?.walletID else { return [] }
        let context = DatabaseManager.shared.container.mainContext
        let rows = (try? context.fetch(FetchDescriptor<NostrMessage>(sortBy: [SortDescriptor(\.dateReceived)]))) ?? []
        // outcome is computed, so filtering happens in memory
        return rows.filter { !$0.outcome.isTerminal && $0.tokenString != nil && $0.keypair?.wallet?.walletID == walletID }
    }

    @MainActor
    private func redeem(_ message: NostrMessage) async {
        guard let wallet = activeWallet(),
              let token = try? message.tokenString?.deserializeToken() else { return }
        // Stored before amounts were checked on arrival; retrying would never succeed.
        guard Self.hasValidAmounts(Array(token.proofsByMint.values.joined())) else {
            record(.declined, for: message)
            return
        }
        let firstAttempt = message.outcome == .received
        let context = DatabaseManager.shared.container.mainContext

        let mintURLString = token.proofsByMint.keys.first ?? ""
        guard let mint = wallet.mints.first(where: { $0.recognizes(mintURLString) && !$0.hidden }) else {
            nostrLogger.warning("Received ecash from unknown mint: \(mintURLString)")
            // No alert: an untrusted mint waits in the inbox, flagged by a badge on Settings
            record(.unknownMint, for: message)
            return
        }

        do {
            let event = try await AppSchemaV1.receive(token: token, mint: mint, wallet: wallet, modelContext: context)
            record(.redeemed, for: message, eventID: event.eventID)
            nostrLogger.info("Redeemed ecash message \(message.messageID)")
        } catch CashuError.alreadySpent {
            record(.spent, for: message)
        } catch {
            // Retryable: the next pass (new DM, foreground, inbox refresh) tries again
            record(.failed, for: message)
            nostrLogger.error("Could not redeem ecash message \(message.messageID): \(error)")
            if firstAttempt {
                let detail = AlertDetail(with: error)
                inboxAlert = AlertDetail(title: String(localized: "Could not redeem a Nostr payment"),
                                         description: [detail.title, detail.alertDescription].compactMap { $0 }.joined(separator: "\n"))
            }
        }
    }

    @MainActor
    private func activeWallet() -> Wallet? {
        let descriptor = FetchDescriptor<Wallet>(predicate: #Predicate<Wallet> { $0.active == true })
        return try? DatabaseManager.shared.container.mainContext.fetch(descriptor).first
    }

    @MainActor
    private func record(_ outcome: NostrMessage.Outcome, for message: NostrMessage, eventID: UUID? = nil) {
        // Deleting the receive key during the redeem deletes its messages; a deleted model must not be touched.
        guard !message.isDeleted, message.modelContext != nil else { return }
        // The inbox screen may have redeemed or declined it meanwhile; only a redeem overrides that
        guard outcome == .redeemed || !message.outcome.isTerminal else { return }
        message.outcome = outcome
        if let eventID { message.eventID = eventID }
        do {
            try DatabaseManager.shared.container.mainContext.save()
        } catch {
            nostrLogger.error("Failed to save nostr message outcome: \(error)")
        }
    }
    
    /// DMs are untrusted: proof amounts no wallet could hold are rejected before anything is stored.
    private static func hasValidAmounts(_ proofs: [some ProofRepresenting]) -> Bool {
        !proofs.isEmpty && proofs.allSatisfy { $0.amount > 0 } && proofs.saturatingSum(\.amount) < .max
    }

    /// Attempts to decode content as a PaymentRequestPayload
    /// Returns the decoded payload if successful, nil otherwise
    private func decodePaymentRequestPayload(_ content: String) -> CashuSwift.PaymentRequestPayload? {
        guard let data = content.data(using: .utf8) else {
            nostrLogger.debug("Failed to convert content to data")
            return nil
        }
        
        do {
            let payload = try JSONDecoder().decode(CashuSwift.PaymentRequestPayload.self, from: data)
            guard Self.hasValidAmounts(payload.proofs) else {
                nostrLogger.warning("Ignoring PaymentRequestPayload with invalid proof amounts")
                return nil
            }
            nostrLogger.debug("Successfully decoded PaymentRequestPayload")
            return payload
        } catch {
            nostrLogger.debug("Failed to decode PaymentRequestPayload: \(error.localizedDescription)")
            return nil
        }
    }
    
    // MARK: - Receive Keys

    /// A receive key rehydrated from the database, ready for filter construction and unsealing.
    struct ReceiveKey {
        let keypair: Keypair
        let publicKeyHex: String
        let dateCreated: Date
        let isLegacy: Bool
    }

    /// Fetches the active wallet's non-archived receive keys from the database.
    @MainActor
    func activeReceiveKeys() -> [ReceiveKey] {
        let context = DatabaseManager.shared.container.mainContext

        let activeWalletID: UUID
        do {
            let wallets = try context.fetch(FetchDescriptor<Wallet>(predicate: #Predicate<Wallet> { $0.active == true }))
            guard let wallet = wallets.first else { return [] }
            activeWalletID = wallet.walletID
        } catch {
            nostrLogger.error("Failed to fetch active wallet: \(error)")
            return []
        }

        let rows = (try? context.fetch(FetchDescriptor<NostrKeypair>())) ?? []

        // isActive is computed (90-day cutoff), so filtering happens in memory
        return rows
            .filter { $0.wallet?.walletID == activeWalletID && $0.isActive }
            .compactMap { row in
                guard let keypair = NostrKeyMaterial.parseKeypair(row.privateKeyHex) else {
                    nostrLogger.warning("Could not parse stored receive key \(row.keypairID)")
                    return nil
                }
                return ReceiveKey(keypair: keypair,
                                  publicKeyHex: row.publicKeyHex,
                                  dateCreated: row.dateCreated,
                                  isLegacy: row.isLegacy)
            }
    }

    /// The kind-1059 filter covering all currently active receive keys, or nil if there are none.
    @MainActor
    private func currentGiftWrapFilter() -> Filter? {
        let keys = activeReceiveKeys()
        return NostrKeyMaterial.giftWrapFilter(activePubkeys: keys.map(\.publicKeyHex),
                                               earliestCreation: keys.map(\.dateCreated).min(),
                                               containsLegacy: keys.contains(where: \.isLegacy))
    }
}
