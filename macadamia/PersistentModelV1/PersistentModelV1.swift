import CashuSwift
import Foundation
import SwiftData
import secp256k1
import OSLog

fileprivate let databaseLogger = Logger(subsystem: "macadamia", category: "DatabaseManager")


typealias Wallet = AppSchemaV1.Wallet
typealias Mint = AppSchemaV1.Mint
typealias Proof = AppSchemaV1.Proof
typealias Event = AppSchemaV1.Event
typealias Unit = Currency.Unit
typealias BlankOutputSet = AppSchemaV1.BlankOutputSet
typealias NostrKeypair = AppSchemaV1.NostrKeypair
typealias NostrMessage = AppSchemaV1.NostrMessage

class DatabaseManager {
    static let shared = DatabaseManager()
    
    private(set) var container: ModelContainer
    /// Set when the store on disk could not be opened; the app then shows an error instead of the wallet.
    private(set) var loadError: Error?
    
    // App group identifier - update this with your actual app group ID
    private static let appGroupID = "group.com.cypherbase.macadamia"
    
    private init() {
        let schema = Schema([
            Wallet.self,
            Proof.self,
            Mint.self,
            Event.self,
            NostrKeypair.self,
            NostrMessage.self,
        ])
        
        // Try to use app group container
        var modelConfiguration: ModelConfiguration
        
        if let appGroupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: DatabaseManager.appGroupID) {
            databaseLogger.info("App group container found at: \(appGroupURL.path)")
            
            // Ensure Library/Application Support directory exists to avoid CoreData verbose errors
            let libraryURL = appGroupURL.appendingPathComponent("Library")
            let appSupportURL = libraryURL.appendingPathComponent("Application Support")
            if !FileManager.default.fileExists(atPath: appSupportURL.path) {
                do {
                    try FileManager.default.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
                    databaseLogger.info("Created Application Support directory in app group")
                } catch {
                    databaseLogger.error("Failed to create Application Support directory: \(error)")
                }
            }
            
            // Check if we need to migrate
            DatabaseManager.performMigrationIfNeeded(to: appGroupURL, appGroupID: DatabaseManager.appGroupID)
            
            modelConfiguration = ModelConfiguration(
                schema: schema,
                isStoredInMemoryOnly: false,
                groupContainer: .identifier(DatabaseManager.appGroupID)
            )
            databaseLogger.info("Using app group database")
        } else {
            databaseLogger.warning("App group container not found, using default location")
            modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        }
        
        do {
            container = try ModelContainer(for: schema, configurations: [modelConfiguration])
            databaseLogger.info("DatabaseManager initialized successfully")
        } catch {
            // Crashing here would repeat on every launch. Leave the store on disk untouched instead.
            databaseLogger.critical("Could not create ModelContainer: \(error)")
            loadError = error
            container = try! ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        }
    }
    
    private static func performMigrationIfNeeded(to appGroupURL: URL, appGroupID: String) {
        let migrationKey = "DatabaseMigratedToAppGroup"
        let userDefaults = UserDefaults(suiteName: appGroupID) ?? UserDefaults.standard
        
        // Check if already migrated
        if userDefaults.bool(forKey: migrationKey) {
            databaseLogger.info("Database already migrated to app group")
            return
        }
        
        // Find default database location
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, 
                                                       in: .userDomainMask).first else {
            databaseLogger.info("Could not find application support directory")
            return
        }
        
        let defaultStoreURL = appSupport.appendingPathComponent("default.store")
        let fileManager = FileManager.default
        
        // Check if default store exists
        if !fileManager.fileExists(atPath: defaultStoreURL.path) {
            databaseLogger.info("No existing database found at default location, starting fresh")
            userDefaults.set(true, forKey: migrationKey)
            return
        }
        
        // Perform migration
        do {
            databaseLogger.info("Starting database migration from: \(defaultStoreURL.path)")
            
            // SwiftData expects the database in Library/Application Support within the app group
            let libraryURL = appGroupURL.appendingPathComponent("Library")
            let appSupportURL = libraryURL.appendingPathComponent("Application Support")
            let targetStoreURL = appSupportURL.appendingPathComponent("default.store")
            
            // Create the directory structure if needed
            if !fileManager.fileExists(atPath: appSupportURL.path) {
                try fileManager.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
                databaseLogger.info("Created Application Support directory in app group")
            }
            
            // Copy the main store file
            if fileManager.fileExists(atPath: targetStoreURL.path) {
                try fileManager.removeItem(at: targetStoreURL)
            }
            try fileManager.copyItem(at: defaultStoreURL, to: targetStoreURL)
            databaseLogger.info("Copied database file to app group Application Support")
            
            // Copy associated files (.store-shm, .store-wal)
            let storeDir = defaultStoreURL.deletingLastPathComponent()
            let storeName = defaultStoreURL.deletingPathExtension().lastPathComponent
            
            for suffix in ["-shm", "-wal"] {
                let sourceFile = storeDir.appendingPathComponent("\(storeName).store\(suffix)")
                if fileManager.fileExists(atPath: sourceFile.path) {
                    let targetFile = appSupportURL.appendingPathComponent("\(storeName).store\(suffix)")
                    try? fileManager.copyItem(at: sourceFile, to: targetFile)
                    databaseLogger.info("Copied \(suffix) file")
                }
            }
            
            // Mark migration as complete
            userDefaults.set(true, forKey: migrationKey)
            userDefaults.synchronize()
            
            databaseLogger.info("Database migration completed successfully")
            
            // Create backup by renaming old files
            let backupURL = defaultStoreURL.appendingPathExtension("backup")
            try? fileManager.moveItem(at: defaultStoreURL, to: backupURL)
            databaseLogger.info("Created backup of original database")
            
        } catch {
            databaseLogger.error("Failed to migrate database: \(error)")
            // Don't mark as migrated so we can retry
        }
    }
    
    func newContext() -> ModelContext {
        return ModelContext(container)
    }
}

enum AppSchemaV1: VersionedSchema {
    
    static let versionIdentifier = Schema.Version(1,0,0)
    
    static var models: [any PersistentModel.Type] {
        [Wallet.self,
         Mint.self,
         Proof.self,
         Event.self,
         NostrKeypair.self,
         NostrMessage.self]
    }
    
    @Model
    final class Wallet {
        
        @Attribute(.unique)
        var walletID: UUID
        
        var mnemonic: String
        var seed: String
        var active: Bool
        var name: String?
        
        var privateKeyData: Data?

        /// Next NUT-20 quote-locking child index. Optional for existing stores.
        var mintQuoteCounter: Int?

        @Relationship(inverse: \Mint.wallet)
        var mints: [Mint]

        var proofs: [Proof]
        var dateCreated: Date

        @Relationship(deleteRule: .cascade ,inverse: \Event.wallet)
        var events: [Event]

        init(mnemonic: String, seed: String, active:Bool = true) {
            self.walletID = UUID()
            self.mnemonic = mnemonic
            self.seed = seed
            self.active = active
            self.dateCreated = Date()
            self.mints = []
            self.proofs = []
            self.events = []
        }
        
        func balance(of unit: Unit = .sat, state: Proof.State = .valid) -> Int {
            var sum = 0
            for mint in self.mints.filter({ $0.hidden == false }) {
                sum = sum.saturatingAdd(mint.proofs?.filter({ $0.currencyUnit == unit && $0.state == state }).sum ?? 0)
            }
            return sum
        }
        
        var publicKeyString: String? {
            guard let data = self.privateKeyData,
                  let key = try? secp256k1.Signing.PrivateKey(dataRepresentation: data) else {
                return nil
            }
            return String(bytes: key.publicKey.dataRepresentation)
        }
    }

    @Model
    final class Mint: MintRepresenting {
        
        @Attribute(.unique)
        var mintID: UUID
        
        var url: URL
        // Only addresses verified through an already trusted endpoint belong here.
        var alternateURLs: [URL]?
        var keysets: [CashuSwift.Keyset]
        var nickName: String?
        var dateAdded: Date
        
        var lastDismissedMOTDHash: String?
     
        var wallet: Wallet?
        
        var userIndex: Int?

        var proofs: [Proof]?
        
        var events: [Event]?
        
        var hidden: Bool = false
        
        private var infoData: Data?
        private var infoLastUpdated = Date.now

        required init(url: URL, keysets: [CashuSwift.Keyset]) {
            self.mintID = UUID()
            self.url = url
            self.keysets = keysets
            self.dateAdded = Date()
            self.proofs = []
        }
        
        init(_ representation: MintRepresenting) {
            self.mintID = UUID()
            self.url = representation.url
            self.keysets = representation.keysets
            self.dateAdded = Date()
            self.proofs = []
        }
        
        func balance(for unit: Unit) -> Int {
            self.proofs?.filter({ $0.currencyUnit == unit })
                        .filter({ $0.state == .valid })
                        .sum ?? 0
        }
        
        var displayName: String {
            self.nickName ?? self.url.host() ?? self.url.absoluteString
        }
        
        @MainActor
        var supportsMPP: Bool {
            if let infoData {
                guard let info = try? JSONDecoder().decode(CashuSwift.Mint.Info.self,
                                                           from: infoData) else { return false }
                return info.nuts?.nut15 != nil
            } else {
                return false // it might support MPP we don't know for sure so default to NO
            }
        }
        
        @MainActor
        func loadInfo(invalidateCache: Bool = false) async throws -> CashuSwift.Mint.Info? {
            let oneDayAgo: Date = Date().addingTimeInterval(-86400)
            
            if let infoData {
                if infoLastUpdated < oneDayAgo || invalidateCache {
                    return try await updatedInfo()
                } else {
                    return try JSONDecoder().decode(CashuSwift.Mint.Info.self, from: infoData)
                }
            } else {
                return try await updatedInfo()
            }
        }
        
        @MainActor
        func updatedInfo() async throws -> CashuSwift.Mint.Info {
            let info = try await CashuSwift.loadMintInfo(from: CashuSwift.Mint(self), session: try await NetworkController.shared.session(for: self.url))
            try await MainActor.run {
                infoData = try JSONEncoder().encode(info)
                infoLastUpdated = Date.now
            }
            return info
        }

        #if DEBUG
        /// Seeds the info cache so preview payment options load without a network request.
        @MainActor
        func setPreviewInfo(_ info: CashuSwift.Mint.Info) throws {
            infoData = try JSONEncoder().encode(info)
            infoLastUpdated = Date.now
        }
        #endif
    }

    @Model
    final class Proof: ProofRepresenting {
        @Attribute(.unique)
        var proofID: UUID
        
        var keysetID: String
        var C: String
        var secret: String
        var amount: Int
        
        var dleq: CashuSwift.DLEQ?

        var state: Proof.State

        private var currencyUnitCode: String = "sat"

        var currencyUnit: Unit {
            get { Unit(code: currencyUnitCode) }
            set { currencyUnitCode = newValue.currencyCode }
        }

        var inputFeePPK:Int

        var dateCreated: Date

        @Relationship(inverse: \Mint.proofs)
        var mint: Mint?

        @Relationship(inverse: \Wallet.proofs)
        var wallet: Wallet?
        
//        @MainActor
        init(keysetID: String,
             C: String,
             secret: String,
             unit: Unit,
             inputFeePPK:Int,
             state: State,
             amount: Int,
             mint: Mint,
             wallet: Wallet) {
            self.proofID = UUID()
            self.keysetID = keysetID
            self.C = C
            self.secret = secret
            self.amount = amount
            self.state = state
            self.mint = mint
            self.wallet = wallet
            self.dateCreated = Date()
            self.currencyUnitCode = unit.currencyCode
            self.inputFeePPK = inputFeePPK
        }

//        @MainActor
        init(_ proofRepresenting: ProofRepresenting,
             unit: Unit,
             inputFeePPK:Int,
             state: State,
             mint: Mint,
             wallet: Wallet) {
            self.proofID = UUID()
            self.keysetID = proofRepresenting.keysetID
            self.C = proofRepresenting.C
            self.amount = proofRepresenting.amount
            self.secret = proofRepresenting.secret
            self.dleq = proofRepresenting.dleq
            self.wallet = wallet
            self.mint = mint
            self.currencyUnitCode = unit.currencyCode
            self.inputFeePPK = inputFeePPK
            self.state = state
            self.dateCreated = Date()
        }

        enum State: Codable, Comparable {
            case valid
            case pending
            case spent
        }
    }

    @Model
    final class Event {
        @Attribute(.unique)
        var eventID: UUID
        
        var date: Date

        private var currencyUnitCode: String = "sat"

        var currencyUnit: Unit {
            get { Unit(code: currencyUnitCode) }
            set { currencyUnitCode = newValue.currencyCode }
        }

        var shortDescription: String
        var visible: Bool
        var kind: Kind
        var wallet: Wallet?
        
        // Canonical storage for new mint quotes: manually (de)serialized JSON, like
        // bolt11MeltQuoteData/token/blankOutputs. A `try?` decode means a future MintQuote shape
        // change can never trap on property access.
        private var bolt11MintQuoteData: Data?

        // Legacy composite attribute for rows written by the App Store / `main` build (before
        // `bolt11MintQuoteData` existed). It MUST keep the exact persistent name `bolt11MintQuote`:
        // SwiftData lightweight migration preserves a composite's data across a pure retype, but
        // DROPS it when the attribute is renamed (e.g. via @Attribute(originalName:)) — proven by
        // the migration tests. Typed as an all-optional mirror so decoding pre-`unit` rows can never
        // trap. Read-only fallback; the typed accessor below is `mintQuote`.
        private var bolt11MintQuote: StoredBolt11MintQuote?

        private var bolt11MeltQuoteData: Data? // SwiftData is unable to serialize CashuSwift.Bolt11.MeltQuote so we do it ourselves
        
        var amount: Int?
        var expiration: Date?
        var longDescription: String?
        
        var proofs: [Proof]?
        
        var memo: String?
        
        
//        var token: CashuSwift.Token? // commenting this out will lead to deletion via lightweight db migration
        private var tokenData: Data?
        
        @Relationship(deleteRule: .noAction, inverse: \Mint.events)
        var mints: [Mint]?
        
        var preImage: String?
        
        // Persistence for NUT-08 blank outputs and secrets, blinding factors to allow for melt operation repeatability
        // another case where SwiftData refuses to store the "complex" codable struct
        // so we need to (de-) serialize it ourselves
        private var blankOutputData: Data?

        // NUT-30 withdrawals persist the library's whole melt context (inputs, blank
        // outputs, keyset snapshot) instead of `blankOutputData`. Additive optional
        // like the fee columns, so legacy rows read nil.
        private var onchainMeltContextData: Data?

        // Saved before a swap, including random locked outputs that a seed cannot restore.
        var sendContextData: Data?
        // A pending operation keeps its endpoints when the user changes a mint's connection.
        var connectionURLs: [String: URL]?
        
        var redeemed: Bool?

        var groupingID: UUID?

        // Dedicated transfer endpoints, set on creation for new transfer events.
        // nil on rows written before these fields existed — those resolve via the
        // proofs relationship / positional order in `transferMints`. Deliberately
        // unidirectional: `mints` keeps the only explicit inverse pair with
        // Mint.events, so relationship inference stays unambiguous.
        @Relationship(deleteRule: .nullify)
        var fromMint: Mint?

        @Relationship(deleteRule: .nullify)
        var toMint: Mint?

        // Fee breakdown, both additive optionals so legacy rows read nil and the
        // views hide the rows. Set after init like `fromMint`/`toMint`.
        /// NUT-02 input fee the mint kept on this transaction's ecash inputs
        /// (the swap fee of a send/receive, the input fee of a melt).
        var inputFee: Int?

        /// Fee the mint's payment backend charged beyond the invoice amount
        /// (the Lightning routing fee of a BOLT11/BOLT12 melt). nil for send/receive.
        var paymentFee: Int?

        enum Kind: Codable {
            case pendingMint
            case mint
            case send
            case receive
            case pendingReceive
            case pendingMelt
            case melt
            case restore
            case drain
            case pendingTransfer
            case transfer
        }
        
        init(date: Date,
             unit: Unit,
             shortDescription: String,
             visible: Bool,
             kind: Kind,
             wallet: Wallet,
             mintQuote: CashuSwift.Bolt11.MintQuote? = nil,
             bolt11MeltQuote: CashuSwift.Bolt11.MeltQuote? = nil,
             amount: Int? = nil,
             token: CashuSwift.Token? = nil,
             expiration: Date? = nil,
             longDescription: String? = nil,
             proofs: [Proof]? = nil,
             memo: String? = nil,
             mints: [Mint]? = nil,
             preImage: String? = nil,
             redeemed: Bool? = nil,
             groupingID: UUID? = nil) {
            
            self.eventID = UUID()
            self.date = date
            self.currencyUnitCode = unit.currencyCode
            self.shortDescription = shortDescription
            self.visible = visible
            self.kind = kind
            self.wallet = wallet
            self.bolt11MintQuoteData = mintQuote.flatMap { try? JSONEncoder().encode($0) }
            self.bolt11MeltQuote = bolt11MeltQuote
            self.amount = amount
            self.token = token
            self.expiration = expiration
            self.longDescription = longDescription
            self.proofs = proofs
            self.memo = memo
            self.mints = mints
            self.redeemed = redeemed
            self.groupingID = groupingID
            self.preImage = preImage
        }
        
        var mintQuote: CashuSwift.Bolt11.MintQuote? {
            get {
                if let bolt11MintQuoteData {
                    // A generic quote's stored JSON would also decode as a BOLT11 quote
                    // (unknown keys are ignored), so route on the persisted method first:
                    // BOLT11 rows never contain a `method` key, generic rows always do.
                    if let method = (try? JSONDecoder().decode(StoredQuoteMethodProbe.self, from: bolt11MintQuoteData))?.method,
                       method != CashuSwift.PaymentMethodID.bolt11.rawValue {
                        return nil
                    }
                    return try? JSONDecoder().decode(CashuSwift.Bolt11.MintQuote.self, from: bolt11MintQuoteData)
                }
                // Fall back to the legacy composite for rows migrated from the App Store build.
                return bolt11MintQuote?.asMintQuote
            }
            set {
                bolt11MintQuoteData = newValue.flatMap { try? JSONEncoder().encode($0) }
                bolt11MintQuote = nil // vacate the legacy slot once rewritten
            }
        }

        var genericMintQuote: CashuSwift.Generic.MintQuote? {
            get {
                guard let bolt11MintQuoteData,
                      let quote = try? JSONDecoder().decode(CashuSwift.Generic.MintQuote.self, from: bolt11MintQuoteData),
                      !quote.method.rawValue.isEmpty,
                      quote.method.kind != .bolt11 else {
                    return nil
                }
                return quote
            }
            set {
                bolt11MintQuoteData = newValue.flatMap { try? JSONEncoder().encode($0) }
                bolt11MintQuote = nil // vacate the legacy slot once rewritten
            }
        }

        var bolt11MeltQuote: CashuSwift.Bolt11.MeltQuote? {
            get {
                guard let data = bolt11MeltQuoteData else { return nil }
                // A generic quote's stored JSON would also decode through one of the
                // BOLT11 shapes below, so route on the persisted method first: BOLT11
                // rows never contain a `method` key, generic rows always do.
                if let method = (try? JSONDecoder().decode(StoredQuoteMethodProbe.self, from: data))?.method,
                   method != CashuSwift.PaymentMethodID.bolt11.rawValue {
                    return nil
                }
                // Current shape first. Rows written before the cashu-swift payment-method
                // namespace overhaul stored `unit`/`request` inside a nested `quoteRequest`
                // and had no top-level `unit`, so the current decoder throws on them; fall
                // back to the legacy mirror instead of silently returning nil.
                if let quote = try? JSONDecoder().decode(CashuSwift.Bolt11.MeltQuote.self, from: data) {
                    return quote
                }
                return (try? JSONDecoder().decode(StoredBolt11MeltQuote.self, from: data))?.asMeltQuote
            }
            set {
                bolt11MeltQuoteData = try? JSONEncoder().encode(newValue)
            }
        }

        var genericMeltQuote: CashuSwift.Generic.MeltQuote? {
            get {
                guard let data = bolt11MeltQuoteData,
                      let quote = try? JSONDecoder().decode(CashuSwift.Generic.MeltQuote.self, from: data),
                      !quote.method.rawValue.isEmpty,
                      quote.method.kind != .bolt11 else {
                    return nil
                }
                return quote
            }
            set {
                bolt11MeltQuoteData = newValue.flatMap { try? JSONEncoder().encode($0) }
            }
        }
        
        var blankOutputs: BlankOutputSet? {
            get {
                guard let data = blankOutputData else { return nil }
                return try? JSONDecoder().decode(BlankOutputSet.self, from: data)
            }
            set {
                blankOutputData = try? JSONEncoder().encode(newValue)
            }
        }
        
        var onchainMeltContext: CashuSwift.Onchain.MeltContext? {
            get {
                guard let data = onchainMeltContextData else { return nil }
                return try? JSONDecoder().decode(CashuSwift.Onchain.MeltContext.self, from: data)
            }
            set {
                onchainMeltContextData = newValue.flatMap { try? JSONEncoder().encode($0) }
            }
        }
        
        var token: CashuSwift.Token? {
            get {
                guard let data = tokenData else { return nil }
                return try? JSONDecoder().decode(CashuSwift.Token.self, from: data)
            }
            set {
                tokenData = try? JSONEncoder().encode(newValue)
            }
        }
    }
    
    struct BlankOutputSet: Codable {
        let outputs: [CashuSwift.Output]
        let blindingFactors: [String]
        let secrets: [String]
        
        enum CodingKeys: String, CodingKey {
            case outputs
            case blindingFactors
            case secrets
        }
        
        init(tuple: (outputs: [CashuSwift.Output], blindingFactors: [String], secrets: [String]), event: Event? = nil) {
            self.outputs = tuple.outputs
            self.blindingFactors = tuple.blindingFactors
            self.secrets = tuple.secrets
        }
        
        func tuple() -> (outputs: [CashuSwift.Output], blindingFactors: [String], secrets: [String]) {
            (outputs, blindingFactors, secrets)
        }
    }

    /// An ephemeral nostr keypair generated for a single payment request (NUT-18 nostr
    /// transport). Stored in the database — NOT the keychain — so it shares the wallet's
    /// lifecycle and cannot survive an app uninstall. Key material is kept as plain hex
    /// strings because this file is compiled into the messages extension, which does not
    /// link NostrSDK.
    @Model
    final class NostrKeypair {

        @Attribute(.unique)
        var keypairID: UUID

        /// 64-character lowercase hex private key
        var privateKeyHex: String

        /// 64-character lowercase hex public key, cached for subscription filter construction
        var publicKeyHex: String

        var dateCreated: Date

        /// The paymentId of the payment request this key was generated for;
        /// nil for the key imported from the legacy keychain storage.
        var paymentId: String?

        /// Whether this key was imported from the legacy single-key keychain storage.
        var isLegacy: Bool

        // Deliberately unidirectional (no inverse on Wallet), like Event.fromMint/toMint:
        // Wallet keeps its single explicit inverse pair and its stored schema stays untouched.
        @Relationship(deleteRule: .nullify)
        var wallet: Wallet?

        @Relationship(deleteRule: .cascade, inverse: \NostrMessage.keypair)
        var messages: [NostrMessage]

        /// Keys stop being included in relay subscriptions this long after creation.
        static let activeLifetime: TimeInterval = 90 * 24 * 60 * 60

        var isActive: Bool {
            Date().timeIntervalSince(dateCreated) < Self.activeLifetime
        }

        init(privateKeyHex: String,
             publicKeyHex: String,
             paymentId: String?,
             isLegacy: Bool = false,
             wallet: Wallet?) {
            self.keypairID = UUID()
            self.privateKeyHex = privateKeyHex
            self.publicKeyHex = publicKeyHex
            self.dateCreated = Date()
            self.paymentId = paymentId
            self.isLegacy = isLegacy
            self.wallet = wallet
            self.messages = []
        }
    }

    /// Ledger row for a gift-wrapped nostr message the wallet has processed, keyed by the
    /// unsealed rumor's event id. Lets the receive pipeline skip messages relays replay
    /// across launches without re-checking proof state or re-attempting a redeem.
    @Model
    final class NostrMessage {

        /// The unsealed rumor's nostr event id (hex).
        @Attribute(.unique)
        var messageID: String

        var dateReceived: Date

        private var outcomeRawValue: String

        var outcome: Outcome {
            get { Outcome(rawValue: outcomeRawValue) ?? .failed }
            set { outcomeRawValue = newValue.rawValue }
        }

        /// eventID of the history Event created on a successful redeem, if any.
        var eventID: UUID?

        var keypair: NostrKeypair?

        /// The received token (cashuB), kept so the inbox can show and redeem it after relays
        /// stop replaying the message. Nil for rows recorded before the inbox existed.
        var tokenString: String?

        enum Outcome: String {
            case received      // retryable: stored, not attempted yet
            case redeemed      // terminal: proofs were swapped into the wallet
            case spent         // terminal: proofs were already spent elsewhere
            case unknownMint   // retryable: the user may add the mint later
            case failed        // retryable: transient network or mint error
            case declined      // terminal: the user turned it down; kept so relay replays stay ignored

            var isTerminal: Bool { self == .redeemed || self == .spent || self == .declined }
        }

        /// A payment from a mint the active wallet doesn't know, waiting for the user to
        /// redeem or decline it.
        var awaitsAction: Bool { outcome == .unknownMint && keypair?.wallet?.active == true }

        init(messageID: String,
             outcome: Outcome,
             eventID: UUID? = nil,
             keypair: NostrKeypair?,
             tokenString: String? = nil) {
            self.messageID = messageID
            self.dateReceived = Date()
            self.outcomeRawValue = outcome.rawValue
            self.eventID = eventID
            self.keypair = keypair
            self.tokenString = tokenString
        }
    }

    /// Decodes only the `method` key of a stored quote blob, to route between the
    /// BOLT11-typed and generic accessors. Rows written from BOLT11 quotes (current
    /// shape and the legacy mirrors) never contain a `method` key — it is a computed
    /// property excluded from their CodingKeys — while generic-method rows always
    /// do: the library grafts the method into the quote's raw JSON on creation.
    fileprivate struct StoredQuoteMethodProbe: Decodable {
        let method: String?
    }

    /// All-optional mirror of the persisted `CashuSwift.Bolt11.MintQuote` columns, used as the
    /// type of the legacy `Event.bolt11MintQuote` composite attribute.
    ///
    /// `Event.bolt11MintQuote` was stored as a SwiftData composite attribute by the App Store
    /// build. When `CashuSwift.Bolt11.MintQuote` gained the non-optional `unit` field, SwiftData's
    /// synthesized decoder began force-decoding `unit`, trapping (EXC_BREAKPOINT) on rows written
    /// before the field existed. Reusing the same attribute name but retyping it to this all-optional
    /// type fixes the trap (a missing column yields `nil`) AND keeps the data: SwiftData preserves a
    /// composite across a pure retype, but drops it if the attribute is renamed. New quotes are
    /// written to `bolt11MintQuoteData` instead, so this is a read-only fallback for migrated rows.
    struct StoredBolt11MintQuote: Codable {
        var quote: String?
        var request: String?
        var amount: Int?
        var unit: String?
        var state: CashuSwift.QuoteState?
        var expiry: Int?

        /// Maps the legacy columns back to a real quote, defaulting the unit that old rows lack.
        var asMintQuote: CashuSwift.Bolt11.MintQuote? {
            guard let quote, let request else { return nil }
            return CashuSwift.Bolt11.MintQuote(quote: quote,
                                               request: request,
                                               amount: amount,
                                               unit: unit ?? "sat",
                                               state: state,
                                               expiry: expiry)
        }
    }

    /// Legacy-shape mirror of `Event.bolt11MeltQuote`'s serialized JSON.
    ///
    /// Unlike the mint quote, the melt quote was always stored as manually serialized JSON in
    /// `bolt11MeltQuoteData` (never a composite attribute), so old rows can't trap on access —
    /// but they *can* fail to decode. Before the cashu-swift payment-method namespace overhaul
    /// (0.3.1), `CashuSwift.Bolt11.MeltQuote` had no top-level `unit` and kept the invoice and
    /// unit inside a nested `quoteRequest`. The current type makes `unit` a non-optional
    /// top-level field, so `JSONDecoder` throws `keyNotFound("unit")` on those rows and the
    /// `try?` getter returns nil — which is why pending payments created on the App Store build
    /// show no quote info and can't have their state checked. This all-optional type decodes the
    /// same bytes, recovers `unit`/`request` from `quoteRequest`, and rebuilds a real quote.
    struct StoredBolt11MeltQuote: Codable {
        var quote: String?
        var amount: Int?
        var feeReserve: Int?
        var state: CashuSwift.QuoteState?
        var expiry: Int?
        var paymentPreimage: String?
        var quoteRequest: LegacyRequest?

        /// The pre-overhaul nested request that carried the unit and invoice.
        struct LegacyRequest: Codable {
            var unit: String?
            var request: String?
        }

        enum CodingKeys: String, CodingKey {
            case quote, amount, state, expiry, quoteRequest
            case feeReserve = "fee_reserve"
            case paymentPreimage = "payment_preimage"
        }

        /// Rebuilds a current melt quote, hoisting the nested unit/invoice and defaulting the
        /// unit that old rows lack. `change` is intentionally dropped — it's never read back from
        /// a stored quote (only from a live melt result), so we avoid decoding the legacy shape.
        var asMeltQuote: CashuSwift.Bolt11.MeltQuote? {
            guard let quote else { return nil }
            return CashuSwift.Bolt11.MeltQuote(quote: quote,
                                               request: quoteRequest?.request,
                                               amount: amount ?? 0,
                                               unit: quoteRequest?.unit ?? "sat",
                                               feeReserve: feeReserve ?? 0,
                                               state: state,
                                               expiry: expiry,
                                               paymentPreimage: paymentPreimage,
                                               change: nil)
        }
    }

    ///Insert the specified list of SwiftData model objects into the model context and save the new state.
    @MainActor
    static func insert(_ models: [any PersistentModel], into modelContext: ModelContext) {
        models.forEach({ modelContext.insert($0) })
        do {
            try modelContext.save()
            databaseLogger.info("successfully added \(models.count) object\(models.count == 1 ? "" : "s") to the database.")
        } catch {
            databaseLogger.error("Saving SwiftData model context failed with error: \(error)")
        }
    }
    
    static func keysetCollisionError(_ colliding: [Mint]) -> macadamiaError {
        .mintVerificationError("This mint's keysets collide with \(colliding.map(\.displayName).joined(separator: ", ")). It should not be used and might not be trustworthy.")
    }

    @MainActor
    static func addMint(_ mint: MintRepresenting,
                        to context: ModelContext,
                        hidden: Bool = false,
                        proofs: [ProofRepresenting]? = nil) throws -> Mint {
        
        guard let activeWallet = try context.fetch(FetchDescriptor<Wallet>()).first(where: { $0.active == true }) else {
            throw macadamiaError.databaseError("Unable to fetch active wallet.")
        }
        
        let mints = activeWallet.mints
        
        guard !mint.keysets.isEmpty, mint.keysets.allSatisfy(\.validID) else {
            throw macadamiaError.mintVerificationError("This mint is using invalid keyset IDs, you should not trust it.")
        }
        
        if let mint = mints.first(where: { $0.matches(mint) }) {
            databaseLogger.info("mint \(mint.url) is already in the database")
            if mint.hidden != hidden { mints.setHidden(hidden, for: mint) }
            addProofs(proofs, to: mint)
            return mint
        } else {
            // Hidden mints retain counters and proofs and must participate in identity checks.
            if let colliding = mints.keysetCollisions(with: mint) {
                throw keysetCollisionError(colliding)
            }
            
            let newMint = Mint(mint)
            newMint.wallet = activeWallet
            newMint.hidden = hidden
            newMint.userIndex = hidden ? 10000 : mints.count + 1 // + 1 because mints does not contain the new mint yet FIXME: not ideal
            context.insert(newMint)
            addProofs(proofs, to: newMint)
            try context.save()
            databaseLogger.info("added new mint with URL \(mint.url.absoluteString)")
            return newMint
        }
        
        func addProofs(_ proofs: [ProofRepresenting]?, to mint: Mint) {
            if let proofs,
               let mintProofs = mint.proofs,
               let keyset = mint.keysets.first(where: { $0.keysetID == proofs.first?.keysetID }) {
                let inputFee = keyset.inputFeePPK
                var internalProofs = [Proof]()
                for p in proofs {
                    // Token proofs are unverified here; a non-positive amount can never be valid.
                    if p.amount > 0, !mintProofs.contains(where: { $0.matches(p) }) { // inefficient duplicate check
                        internalProofs.append(Proof(p, unit: Unit(code: keyset.unit),
                                                    inputFeePPK: inputFee,
                                                    state: .valid,
                                                    mint: mint,
                                                    wallet: activeWallet))
                    }
                }
                mint.proofs?.append(contentsOf: internalProofs)
                internalProofs.forEach({ context.insert($0) })
            }
        }
    }
}

extension Array where Element == Mint {
    func setHidden(_ hidden: Bool, for mint: Mint) {
        guard self.contains(mint) else {
            // log...
            return
        }
        
        mint.hidden = hidden
         
        let visible = self.filter({ $0.hidden == false })
                          .sorted(by: { $0.userIndex ?? 0 < $1.userIndex ?? 0})
        
        mint.userIndex = hidden ? 10000 : visible.count
        for i in 0..<visible.count {
            visible[i].userIndex = i
        }
    }
    
    func keysetCollisions(with mint: MintRepresenting) -> [Mint]? {
        
        let mintIDs = Set(mint.keysets.map(\.keysetID))
        // Keyset ids come from mints; one that has no numerical form can only collide by id.
        let mintNumerical = Set(mintIDs.compactMap({ try? CashuSwift.numericalRepresentation(of: $0) }))
        
        var collidingMints: [Mint] = []
        
        for existingMint in self {
            let existingIDs = Set(existingMint.keysets.map(\.keysetID))
            let existingNumerical = Set(existingIDs.compactMap({ try? CashuSwift.numericalRepresentation(of: $0) }))
            
            // Check for direct ID collision or numerical representation collision
            if !existingIDs.isDisjoint(with: mintIDs) || !existingNumerical.isDisjoint(with: mintNumerical) {
                collidingMints.append(existingMint)
            }
        }
        
        return collidingMints.isEmpty ? nil : collidingMints
    }
    
    func containsKeysetCollision(with mint: MintRepresenting) -> Bool {
        return keysetCollisions(with: mint) != nil
    }
}

/// Amounts, fees and rates come from tokens and mints. Arithmetic on them saturates instead of
/// trapping; a clamped value then fails a balance check or the mint's own validation.
extension Int {
    func saturatingAdd(_ other: Int) -> Int {
        let (result, overflow) = addingReportingOverflow(other)
        return overflow ? (other > 0 ? .max : .min) : result
    }

    func saturatingSubtract(_ other: Int) -> Int {
        let (result, overflow) = subtractingReportingOverflow(other)
        return overflow ? (other < 0 ? .max : .min) : result
    }

    func saturatingMultiply(_ other: Int) -> Int {
        let (result, overflow) = multipliedReportingOverflow(by: other)
        return overflow ? ((self < 0) == (other < 0) ? .max : .min) : result
    }

    /// `Int(value)` traps on NaN, infinity and out-of-range doubles.
    init(saturating value: Double) {
        if value.isNaN { self = 0 }
        else if value >= Double(Int.max) { self = .max }
        else if value <= Double(Int.min) { self = .min }
        else { self = Int(value) }
    }
}

extension Sequence {
    func saturatingSum(_ value: (Element) -> Int) -> Int {
        reduce(0) { $0.saturatingAdd(value($1)) }
    }
}

// TODO: MOVE TO LIBRARY
extension CashuSwift.Token {
    func sum() -> Int {
        proofsByMint.values.joined().saturatingSum(\.amount)
    }
}

extension CashuSwift.Keyset: @retroactive Equatable {
    public static func == (lhs: CashuSwift.Keyset, rhs: CashuSwift.Keyset) -> Bool {
        lhs.keys == rhs.keys
    }
}

extension MintRepresenting {
    /// Requires a known connection address and a matching keyset.
    ///For use instead of `==` which checks `PersistentIdentifiers` only
    func matches(_ mint: MintRepresenting) -> Bool {
        ((self as? Mint)?.recognizes(mint.url) ?? self.url.matches(mint.url)) &&
        MintConnections.sharesKeys(self.keysets, mint.keysets)
    }
}

extension Array where Element == Proof {
    func sendable() -> [CashuSwift.Proof] {
        self.map { p in
            CashuSwift.Proof(p)
        }
    }
}

extension Array where Element == Proof {
    func setState(_ state: Proof.State) {
        self.forEach { $0.state = state }
    }

    /// NUT-02 input fee for spending these proofs: ceil(Σ ppk / 1000), the same
    /// formula as `Mint.select` and `CashuSwift.calculateFee`.
    var inputFee: Int {
        saturatingSum(\.inputFeePPK).saturatingAdd(999) / 1000
    }
}

extension ProofRepresenting {
    func matches(_ proof: ProofRepresenting) -> Bool {
        self.keysetID == proof.keysetID && self.C == proof.C
    }
}
