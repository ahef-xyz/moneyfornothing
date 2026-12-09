import Foundation
import MFNCore

/// Any bank through YAXI (protocol v12, docs/v0.7.0.md). Read-only: accounts, balances, transactions.
///
/// Flow of a sync:
/// - `accounts()`: with a stored consent the account list comes from the state if it is younger than a
///   day (no call), else from YAXI without user interaction. No consent yet, or YAXI says the consent
///   needs the user again: a new consent with the bank login and the bank's questions through the
///   presenter, only when the user is at the Mac (`AuthInteraction`).
/// - `balance(for:)`: one balances call per account (routex-client-swift 0.7.0 takes one account).
/// - `transactions(for:since:)`: one call per account, from `since` (first import: as far back as the
///   bank allows, at most `firstImportDays`).
/// - Balances and transactions may ask for an approval too (some banks want one for transactions),
///   only in a sync the user started (`AuthInteraction.isUserStarted`). The timer and the sync after
///   unlocking end with `authRequired`, and contact the bank again only after every call with a due
///   approval succeeded in a sync the user started (`dueApprovals`, stored before the bank asks).
/// - The login goes out at most once for the balances and once for the transactions of an account
///   in a sync (YAXI may need it for each approval), plus once for a new consent, and never after a
///   rejection.
///
/// After every call the newest consent replaces the stored one (M0: YAXI rotates it).
public actor YAXIConnector: BankConnector {
    public nonisolated let id: ConnectorID = .yaxi
    public nonisolated let connectionID: ConnectionID

    /// First import: how far back to ask; banks that refuse get `fallbackDays`.
    static let firstImportDays = 400
    static let fallbackDays = 89
    /// The stored account list is used for this long before YAXI is asked again.
    static let accountsMaxAge: TimeInterval = 24 * 60 * 60
    /// Never poll a decoupled approval faster than this (O1: whether polls are billed is open).
    static let minimumPollInterval: TimeInterval = 3
    /// Give up waiting for a decoupled approval after this long.
    static let approvalTimeout: TimeInterval = 5 * 60
    static let defaultApprovalMessage = String(localized: "Bitte bestätige den Zugriff in der App deiner Bank.", bundle: .module)

    private let makeBackend: @Sendable () throws -> any YAXIBackend
    private let states: any YAXIStateStore
    private let login: @Sendable () async throws -> YAXILogin?
    private let presenter: (any AuthChallengePresenter)?
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private let usage: YAXIUsage

    private var cachedBackend: (any YAXIBackend)?
    private var session: Data?
    /// What the login was sent for in this sync (`Purpose.key`).
    private var loginsUsed: Set<String> = []

    /// What a call is for: the key for its login limit and its due approval, and a sentence for the
    /// approval (a sync can ask several times).
    private struct Purpose {
        let key: String
        var topic: String?

        static let consent = Purpose(key: "consent")
        /// Up to 0.7.1 one balances call covered all accounts. A due approval stored under this key
        /// becomes one per account (`migratingDueApprovals`).
        static let legacyBalancesKey = "balances"
        static func balances(_ account: Account) -> Purpose {
            let name = YAXIConnector.displayText(account.name)
            return Purpose(key: "balances:\(account.id.rawValue)", topic: String(localized: "Es geht um den Saldo von „\(name)“.", bundle: .module))
        }
        static func transactions(_ account: Account) -> Purpose {
            let name = YAXIConnector.displayText(account.name)
            return Purpose(key: account.id.rawValue, topic: String(localized: "Es geht um die Umsätze von „\(name)“.", bundle: .module))
        }

        func prompt(_ text: String) -> String { topic.map { "\($0)\n\(text)" } ?? text }
    }

    /// The connection state for the current sync: every call writes the newest consent back through `save`.
    private var cachedState: YAXIConnectionState?

    private static let log = YAXIMapper.log

    /// - Parameter login: the bank login for a new consent (O5: stored or asked); `nil` = not available.
    public init(
        connectionID: ConnectionID,
        presenter: (any AuthChallengePresenter)?,
        keyStore: any YAXIKeyStore = KeychainYAXIKeyStore(),
        states: any YAXIStateStore = KeychainYAXIStateStore(),
        login: @escaping @Sendable () async throws -> YAXILogin?
    ) {
        self.init(
            connectionID: connectionID,
            presenter: presenter,
            states: states,
            login: login,
            backend: {
                // Not a login the user could complete here: a setting is missing.
                guard let key = try keyStore.key() else { throw ConnectorError.formatChanged(detail: String(localized: "YAXI-Schlüssel fehlt (Einstellungen → Banken)", bundle: .module)) }
                return try RoutexBackend(key: key)
            }
        )
    }

    init(
        connectionID: ConnectionID,
        presenter: (any AuthChallengePresenter)?,
        states: any YAXIStateStore,
        login: @escaping @Sendable () async throws -> YAXILogin?,
        backend: @escaping @Sendable () throws -> any YAXIBackend,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        now: @escaping @Sendable () -> Date = Date.init,
        usage: YAXIUsage = .shared
    ) {
        self.usage = usage
        self.connectionID = connectionID
        self.presenter = presenter
        self.states = states
        self.login = login
        makeBackend = backend
        self.sleep = sleep
        self.now = now
    }

    // MARK: - BankConnector

    public func accounts() async throws -> [Account] {
        try await bridged { try await self.syncAccounts() }
    }

    public func balance(for account: Account) async throws -> Balance {
        try await bridged { try await self.loadBalance(for: account) }
    }

    public func transactions(for account: Account, since: Date?) async throws -> [Transaction] {
        try await bridged { try await self.loadTransactions(for: account, since: since) }
    }

    private func syncAccounts() async throws -> [Account] {
        // Start of a sync. The key is read anew: a key replaced or removed in Settings applies now.
        session = nil
        cachedBackend = nil
        cachedState = nil
        loginsUsed = []
        var state = try loadState()
        let isFresh = state.consent != nil && !state.accounts.isEmpty
            && state.accountsFetchedAt.map { now().timeIntervalSince($0) < Self.accountsMaxAge } == true
        // Most of this month's free calls are used: only the user starts syncs until next month.
        // A sync costs two calls per account, plus one when the account list is due. One that would
        // reach the pause does not start, so an automatic sync never stops between two accounts.
        try pauseIfNeeded(calls: 2 * state.accounts.count + (isFresh ? 0 : 1))
        try migratingDueApprovals(&state)
        try checkMayContactBank(state)
        if isFresh { return state.accounts.map(\.account) }
        let accounts = try await fetchAccounts(&state)
        // The list is new (first sync, or the bank changed it): the estimate was made without it.
        try pauseIfNeeded(calls: 2 * accounts.count)
        return accounts
    }

    private func pauseIfNeeded(calls: Int) throws {
        guard !Self.isUserStarted, usage.pausesAutomaticSyncs(needing: calls) else { return }
        Self.log.notice("YAXI: Kontingent fast verbraucht, automatischer Abgleich pausiert")
        throw ConnectorError.rateLimited(retryAfter: usage.untilNextMonth)
    }

    /// Never after a rejected login; with an approval due only in a sync the user started.
    private func checkMayContactBank(_ state: YAXIConnectionState) throws {
        if state.loginMark == .rejected { throw ConnectorError.authFailed }
        if state.dueApprovals?.isEmpty == false, !Self.isUserStarted { throw ConnectorError.authRequired(Self.approvalNeeded(state)) }
    }

    /// The account list from YAXI, with a new consent if the stored one needs the user. Leaves the
    /// state of the running sync (session, login limits) alone.
    private func fetchAccounts(_ state: inout YAXIConnectionState) async throws -> [Account] {
        if let consent = state.consent {
            do {
                let outcome = try await backend().accounts(consent: consent, session: nil, userInSession: Self.isUserStarted)
                return try store(accounts: outcome, in: &state)
            } catch {
                guard YAXIErrors.map(error) == .consentNeeded else { throw connectorError(error) }
                Self.log.info("YAXI: Freigabe abgelaufen")
                state.consent = nil
                try save(state)
            }
        }
        return try await newConsent(&state)
    }

    private func loadBalance(for account: Account) async throws -> Balance {
        let known = try await knownLoading(account)
        var state = try loadState()
        guard let reference = YAXIMapper.accountReference(known) else { throw ConnectorError.unsupportedAccount }
        let balances = try await call(&state, purpose: .balances(known.account)) { backend, consent, session, inSession in
            try await backend.balances(consent: consent, account: reference, session: session, userInSession: inSession)
        } interactive: { backend, access, session in
            try await backend.balances(access: access, account: reference, session: session)
        }
        return try YAXIMapper.balance(balances, for: known, asOf: now())
    }

    private func loadTransactions(for account: Account, since: Date?) async throws -> [Transaction] {
        let known = try await knownLoading(account)
        var state = try loadState()
        guard let reference = YAXIMapper.accountReference(known) else { throw ConnectorError.unsupportedAccount }
        let today = BankDay(now())
        var from = since.map(BankDay.init) ?? today.adding(days: -Self.firstImportDays)
        let purpose = Purpose.transactions(known.account)
        let fallback = today.adding(days: -Self.fallbackDays)
        // Only a period at least as long as one this account's bank already refused after a login.
        if let refused = state.refusedDays?[purpose.key], from.days(to: today) >= refused { from = fallback }

        let items: [RXTransaction]
        do {
            items = try await loadTransactions(reference, from: from, purpose: purpose, &state)
        } catch YAXIFailure.periodOutOfBounds {
            guard fallback > from else { throw ConnectorError.formatChanged(detail: "YAXI Zeitraum abgelehnt") }
            Self.log.info("YAXI: Zeitraum zu lang, \(Self.fallbackDays, privacy: .public) Tage")
            // The login is not sent a second time for this account. If the bank wants it again, the
            // sync ends and the user's next one starts with the short period.
            if loginsUsed.contains(purpose.key) {
                state.refusedDays = (state.refusedDays ?? [:]).merging([purpose.key: from.days(to: today)]) { _, new in new }
                try save(state)
            }
            from = fallback
            items = try await loadTransactions(reference, from: from, purpose: purpose, &state)
        }

        let mapped = try items.map { item throws(ConnectorError) in try YAXIMapper.transaction(item, account: known.account, today: today) }
        // Pending transactions are returned regardless of `since` (BankConnector contract).
        let filtered = mapped.filter { $0.status == .pending || $0.effectiveDate >= from }
        Self.log.info("YAXI: \(filtered.count, privacy: .public) Umsätze")
        return Transaction.uniquingIDs(filtered)
    }

    private func loadTransactions(
        _ reference: RXAccountReference, from: BankDay, purpose: Purpose, _ state: inout YAXIConnectionState
    ) async throws(YAXIFailure) -> [RXTransaction] {
        try await call(&state, purpose: purpose) { backend, consent, session, inSession in
            try await backend.transactions(consent: consent, account: reference, from: from, session: session, userInSession: inSession)
        } interactive: { backend, access, session in
            try await backend.transactions(access: access, account: reference, from: from, session: session)
        }
    }

    public func cardStatements(for account: Account) async throws -> [CardStatement] {
        _ = try known(account, in: try loadState())
        return []
    }

    public func securities(for account: Account) async throws -> [SecurityPosition] {
        _ = try known(account, in: try loadState())
        return [] // YAXI has no positions service; depots are not offered (YAXIMapper).
    }

    // MARK: - Calls

    private func backend() throws -> any YAXIBackend {
        if let cachedBackend { return cachedBackend }
        do {
            let made = try makeBackend()
            cachedBackend = made
            return made
        } catch let error as ConnectorError {
            throw error
        } catch {
            throw ConnectorError.formatChanged(detail: "yaxi key")
        }
    }

    private static var isUserStarted: Bool { AuthInteraction.isAllowed && AuthInteraction.isUserStarted }

    /// A call with the stored consent. Keeps the newest consent and session. In a sync the user
    /// started the bank's questions go through the presenter; otherwise a call that needs the user
    /// ends with `authRequired`. The consent stays: the bank may only want this one call approved.
    private func call<Payload: Sendable>(
        _ state: inout YAXIConnectionState, purpose: Purpose,
        refresh: @Sendable (any YAXIBackend, Data, Data?, Bool) async throws -> YAXIOutcome<Payload>,
        interactive: @Sendable (any YAXIBackend, YAXIAccess, Data?) async throws -> YAXIStep<Payload>
    ) async throws(YAXIFailure) -> Payload {
        guard let consent = state.consent else { throw .connector(.sessionExpired) }
        do {
            let outcome: YAXIOutcome<Payload>
            if Self.isUserStarted, presenter != nil {
                outcome = try await askingUser(&state, consent: consent, purpose: purpose, interactive)
            } else {
                outcome = try await refresh(try backend(), consent, session, Self.isUserStarted)
            }
            // Only this call's approval: others of the sync may still be due.
            Self.setDue(false, purpose, in: &state)
            session = outcome.session ?? session
            if let newer = outcome.consent { state.consent = newer }
            if state != cachedState { try save(state) }
            return outcome.payload
        } catch {
            var failure = YAXIErrors.map(error)
            if failure == .consentNeeded { failure = .connector(.authRequired(Self.approvalNeeded(state))) }
            if case .connector(.authRequired) = failure {
                // Kept across locks (the sync state is not): unlocking must not ask again and again.
                Self.setDue(true, purpose, in: &state)
                try save(state)
            }
            throw failure
        }
    }

    private static func setDue(_ due: Bool, _ purpose: Purpose, in state: inout YAXIConnectionState) {
        var all = state.dueApprovals ?? []
        if due { all.insert(purpose.key) } else { all.remove(purpose.key) }
        state.dueApprovals = all.isEmpty ? nil : all
    }

    /// An interactive call with the stored consent. If YAXI needs the login for the bank's question
    /// (`interruptError`), the same call runs once more with it, once per `purpose` and sync. Only
    /// then: a rejected login or any other error is never retried (the bank could block the access).
    private func askingUser<Payload: Sendable>(
        _ state: inout YAXIConnectionState, consent: Data, purpose: Purpose,
        _ interactive: @Sendable (any YAXIBackend, YAXIAccess, Data?) async throws -> YAXIStep<Payload>
    ) async throws -> YAXIOutcome<Payload> {
        do {
            let first = try await interactive(try backend(), .consent(consent), session)
            if case .dialog = first {
                // Before asking: locking while the approval is open loses the sync's result.
                Self.setDue(true, purpose, in: &state)
                try save(state)
            }
            return try await drive(first, for: purpose)
        } catch {
            guard YAXIErrors.map(error) == .consentNeeded, !loginsUsed.contains(purpose.key) else { throw error }
        }
        loginsUsed.insert(purpose.key)
        Self.log.info("YAXI: Abruf braucht die Anmeldung")
        // A fresh start: the session belongs to the call that was interrupted.
        session = nil
        let bank = state.bank
        do {
            return try await driveWithLogin(&state, for: purpose) { backend, login in
                try await interactive(backend, .login(bank: bank, login, consent: consent), nil)
            }
        } catch {
            // Interrupted even with the login: this consent is of no use, the user's next sync
            // asks for a new one.
            if YAXIErrors.map(error) == .consentNeeded { state.consent = nil }
            throw error
        }
    }

    /// The only place that sends the bank login. What happened to it is stored before and after,
    /// because locking the app can lose the result of the sync.
    private func driveWithLogin<Payload: Sendable>(
        _ state: inout YAXIConnectionState, for purpose: Purpose,
        _ start: @Sendable (any YAXIBackend, YAXILogin) async throws -> YAXIStep<Payload>
    ) async throws -> YAXIOutcome<Payload> {
        try Task.checkCancellation()
        if state.loginMark == .rejected { throw ConnectorError.authFailed }
        if state.loginMark == .sent, !Self.isUserStarted { throw ConnectorError.authRequired(Self.approvalNeeded(state)) }
        guard let login = try await login() else { throw ConnectorError.authRequired(Self.approvalNeeded(state)) }
        // The YAXI key may have been replaced or removed while an approval was open.
        cachedBackend = nil
        let backend = try backend()
        try Task.checkCancellation()
        state.loginMark = .sent
        // Until the caller has the result of this call (`setDue(false, …)`).
        Self.setDue(true, purpose, in: &state)
        try save(state)
        do {
            let first = try await start(backend, login)
            // The bank answered: the login was not rejected (so far).
            state.loginMark = nil
            try save(state)
            return try await drive(first, for: purpose)
        } catch {
            switch YAXIErrors.map(error) {
            case .connector(.authFailed): state.loginMark = .rejected
            case .periodOutOfBounds, .consentNeeded: state.loginMark = nil
            case .connector: break
            }
            // `save` logs its failure. The bank's answer must reach the engine either way: it
            // blocks a rejected login too, and the stored due approval still holds back the timer
            // and the sync after unlocking.
            try? save(state)
            throw error
        }
    }

    /// A due approval for the balances of all accounts (up to 0.7.1) is due for each account's balances.
    /// Without a stored account list it stays as it is (it still holds back automatic syncs) until
    /// `store(accounts:)` expands it.
    private func migratingDueApprovals(_ state: inout YAXIConnectionState) throws {
        guard let due = state.dueApprovals, due.contains(Purpose.legacyBalancesKey), !state.accounts.isEmpty else { return }
        state.dueApprovals = Self.expandingLegacy(due, accounts: state.accounts)
        try save(state)
    }

    private static func expandingLegacy(_ due: Set<String>, accounts: [YAXIConnectionState.KnownAccount]) -> Set<String> {
        var due = due
        guard due.remove(Purpose.legacyBalancesKey) != nil else { return due }
        return due.union(accounts.map { Purpose.balances($0.account).key })
    }

    private static func approvalNeeded(_ state: YAXIConnectionState) -> AuthChallenge {
        .pushConfirm(message: state.consent == nil
            ? String(localized: "\(state.bankName) braucht eine neue Freigabe.", bundle: .module)
            : String(localized: "\(state.bankName) braucht eine Freigabe für den Abruf. Starte den Abgleich von Hand.", bundle: .module))
    }

    private func store(accounts outcome: YAXIOutcome<[RXAccount]>, in state: inout YAXIConnectionState) throws -> [Account] {
        session = outcome.session ?? session
        if let consent = outcome.consent { state.consent = consent }
        let known = outcome.payload.compactMap { YAXIMapper.account($0, connection: connectionID) }
        state.accounts = known
        // An account the bank no longer lists has no call that could clear its approval.
        let current = Set(known.flatMap { [Purpose.transactions($0.account).key, Purpose.balances($0.account).key] })
            .union([Purpose.consent.key])
        let due = state.dueApprovals.map { Self.expandingLegacy($0, accounts: known) }?.intersection(current) ?? []
        state.dueApprovals = due.isEmpty ? nil : due
        state.accountsFetchedAt = now()
        try save(state)
        Self.log.notice("YAXI: \(known.count, privacy: .public) Konten")
        return known.map(\.account)
    }

    // MARK: - New consent

    private func newConsent(_ state: inout YAXIConnectionState) async throws -> [Account] {
        let reason = Self.approvalNeeded(state)
        guard AuthInteraction.isAllowed, presenter != nil else { throw ConnectorError.authRequired(reason) }
        Self.log.info("YAXI: neue Freigabe")
        let bank = state.bank
        let outcome: YAXIOutcome<[RXAccount]>
        do {
            outcome = try await driveWithLogin(&state, for: .consent) { backend, login in
                try await backend.consent(bank: bank, login: login)
            }
        } catch {
            throw connectorError(error)
        }
        guard outcome.consent != nil else { throw ConnectorError.formatChanged(detail: "yaxi: keine Freigabe erhalten") }
        // A fresh approval may open the long period again.
        state.refusedDays = nil
        Self.setDue(false, .consent, in: &state)
        return try store(accounts: outcome, in: &state)
    }

    /// Answers the bank's questions through the presenter until the call is done.
    private func drive<Payload: Sendable>(_ first: YAXIStep<Payload>, for purpose: Purpose) async throws -> YAXIOutcome<Payload> {
        var step = first
        while true {
            switch step {
            case let .done(outcome):
                return outcome
            case let .dialog(dialog, next):
                if case .poll = dialog.input {
                    step = try await poll(dialog, for: purpose, next: next)
                } else {
                    step = try await next(try await answer(dialog, for: purpose))
                }
            }
        }
    }

    private func answer(_ dialog: YAXIDialog, for purpose: Purpose) async throws -> YAXIAnswer {
        let message = dialog.message.map(Self.displayText).flatMap { $0.isEmpty ? nil : $0 }
        switch dialog.input {
        case .poll:
            return .confirmed // handled by `poll`
        case .confirm:
            let response = try await present(.pushConfirm(message: purpose.prompt(message ?? Self.defaultApprovalMessage)))
            guard response == .confirmed else { throw ConnectorError.cancelled }
            return .confirmed
        case let .field(secret, minLength, maxLength):
            let length = minLength != nil && minLength == maxLength ? maxLength ?? 0 : 0
            let prompt = purpose.prompt(message ?? (dialog.image == nil ? (secret ? "PIN" : "TAN") : String(localized: "Gib die TAN zur Grafik ein.", bundle: .module)))
            let challenge: AuthChallenge
            if let image = dialog.image {
                // v12: photoTAN or chipTAN optic.
                guard image.data.count <= AuthImage.maximumBytes else { throw ConnectorError.formatChanged(detail: "yaxi image too large") }
                challenge = .imageCode(prompt: prompt, length: length,
                                       image: AuthImage(mimeType: image.mimeType, data: image.data, physicalWidthMM: image.isFlicker ? 62.5 : nil))
            } else if secret {
                // v12: a PIN or password the bank asks for in a dialog: masked, never a code field.
                challenge = .secret(prompt: prompt, length: length)
            } else {
                challenge = .code(prompt: prompt, length: length)
            }
            guard case let .code(code) = try await present(challenge), !code.isEmpty else { throw ConnectorError.cancelled }
            return .text(code)
        case let .selection(options):
            // A single option needs no question.
            if options.count == 1, let only = options.first { return .text(only.key) }
            guard !options.isEmpty else { throw ConnectorError.formatChanged(detail: "yaxi selection dialog") }
            let choices = options.map { AuthOption(key: $0.key, label: Self.displayText($0.label), detail: $0.detail.map(Self.displayText)) }
            guard case let .code(key) = try await present(.choice(prompt: purpose.prompt(message ?? String(localized: "Bitte wähle aus.", bundle: .module)), options: choices)),
                  options.contains(where: { $0.key == key }) else { throw ConnectorError.cancelled }
            return .text(key)
        case let .redirect(url):
            guard url.scheme == "https" else { throw ConnectorError.formatChanged(detail: "yaxi redirect") }
            // v12: a completion with MFN's own scheme opens the system's login window (the bank's
            // page, its own cookies only for this login), not the app's web view (AuthChallengeSheet).
            let request = WebLoginRequest(url: url, completion: .urlPrefix(RoutexBackend.redirectURI), cookieDomains: [],
                                          message: purpose.prompt(String(localized: "Melde dich auf der Seite deiner Bank an und gib den Zugriff frei. MFN sieht dabei weder deine Zugangsdaten noch die Seite.", bundle: .module)))
            _ = try await present(.webLogin(request))
            return .confirmed
        }
    }

    /// Decoupled approval: the sheet stays open while MFN asks the bank again; "Ich habe bestätigt" asks
    /// at once (and shows the sheet again if the bank has not seen the approval yet), closing it cancels.
    private func poll<Payload: Sendable>(
        _ dialog: YAXIDialog, for purpose: Purpose, next: @escaping @Sendable (YAXIAnswer) async throws -> YAXIStep<Payload>
    ) async throws -> YAXIStep<Payload> {
        let message = dialog.message.map(Self.displayText).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultApprovalMessage
        let challenge = AuthChallenge.decoupled(message: purpose.prompt(message), pollInterval: Self.minimumPollInterval)
        guard let presenter else { throw ConnectorError.authRequired(challenge) }
        let signal = ApprovalSignal()
        func show() -> Task<Void, Never> {
            Task {
                do {
                    let response = try await presenter.present(challenge)
                    await signal.finish(response == .confirmed ? .confirmed : .cancelled)
                } catch is CancellationError {
                    // Closed by us after the bank answered.
                } catch {
                    await signal.finish(.cancelled)
                }
            }
        }
        var presentation = show()
        defer { presentation.cancel() }

        let started = now()
        var lastPoll: Date?
        var step = YAXIStep<Payload>.dialog(dialog, next: next)
        while case let .dialog(current, continuation) = step, case let .poll(delay) = current.input {
            if await signal.state == .cancelled { throw ConnectorError.cancelled }
            // Not approved in time: the approval is still due, the user starts it again.
            guard now().timeIntervalSince(started) < Self.approvalTimeout else { throw ConnectorError.authRequired(challenge) }
            let confirmed = await signal.consumeConfirmation()
            if !confirmed {
                try await sleep(max(delay ?? Self.minimumPollInterval, Self.minimumPollInterval))
            } else if let lastPoll {
                // "Bestätigt" right after a poll: still keep the minimum distance between two polls.
                let wait = Self.minimumPollInterval - now().timeIntervalSince(lastPoll)
                if wait > 0 { try await sleep(wait) }
            }
            if await signal.state == .cancelled { throw ConnectorError.cancelled }
            lastPoll = now()
            step = try await continuation(.confirmed)
            // The user said "bestätigt" but the bank still waits: the sheet comes back.
            if confirmed, case let .dialog(again, _) = step, case .poll = again.input {
                presentation = show()
            }
        }
        return step
    }

    private func present(_ challenge: AuthChallenge) async throws -> AuthResponse {
        guard let presenter else { throw ConnectorError.authRequired(challenge) }
        return try await presenter.present(challenge)
    }

    // MARK: - State

    private func loadState() throws -> YAXIConnectionState {
        let state: YAXIConnectionState?
        if let cachedState { return cachedState }
        do {
            state = try states.state(for: connectionID)
        } catch {
            throw ConnectorError.formatChanged(detail: "yaxi state")
        }
        guard let state else { throw ConnectorError.formatChanged(detail: "yaxi: Verbindung ohne Bank") }
        cachedState = state
        return state
    }

    private func save(_ state: YAXIConnectionState) throws(YAXIFailure) {
        let isCurrent: Bool
        do {
            isCurrent = try YAXISetup.stateLock.withLock {
                guard let stored = try states.state(for: connectionID), stored.revision == state.revision else { return false }
                try states.set(state, for: connectionID)
                return true
            }
        } catch {
            cachedState = nil
            Self.log.error("YAXI: Zustand nicht gespeichert")
            throw .connector(.formatChanged(detail: "yaxi state"))
        }
        // The credentials changed or the bank was removed meanwhile: this sync is from before.
        guard isCurrent else {
            cachedState = nil
            Self.log.notice("YAXI: Zugang inzwischen geändert, Abgleich beendet")
            throw .connector(.cancelled)
        }
        cachedState = state
    }

    /// Like `known`, but loads the account list first when this connector has not seen it yet.
    private func knownLoading(_ account: Account) async throws -> YAXIConnectionState.KnownAccount {
        guard account.connectionID == connectionID else { throw ConnectorError.unsupportedAccount }
        var state = try loadState()
        if let known = try? known(account, in: state) { return known }
        // Not a new sync: no reset of its login limits, no second look at the call budget.
        try checkMayContactBank(state)
        _ = try await fetchAccounts(&state)
        return try known(account, in: try loadState())
    }

    private func known(_ account: Account, in state: YAXIConnectionState) throws -> YAXIConnectionState.KnownAccount {
        guard account.connectionID == connectionID, let known = state.accounts.first(where: { $0.account.id == account.id }) else {
            throw ConnectorError.unsupportedAccount
        }
        return known
    }

    /// Every error leaves the connector as `ConnectorError` (protocol contract).
    private func bridged<T>(_ body: () async throws -> T) async throws(ConnectorError) -> T {
        do {
            return try await body()
        } catch {
            let mapped = connectorError(error)
            // Every `formatChanged` detail of this connector is a fixed text without bank data.
            if case let .formatChanged(detail) = mapped {
                Self.log.notice("YAXI: \(detail, privacy: .public)")
            }
            throw mapped
        }
    }

    private func connectorError(_ error: any Error) -> ConnectorError {
        switch YAXIErrors.map(error) {
        case let .connector(connector): connector
        case .consentNeeded: .sessionExpired
        case .periodOutOfBounds: .formatChanged(detail: "YAXI Zeitraum abgelehnt")
        }
    }

    /// Bank text for MFN's own UI: no control, line break or bidirectional formatting characters.
    static func displayText(_ text: String) -> String {
        let scalars = text.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: false
            default: true
            }
        }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
        return cleaned.count > 300 ? String(cleaned.prefix(299)) + "…" : cleaned
    }
}

/// Outcome of the approval sheet while polling (as in FinTS' decoupled handler).
actor ApprovalSignal {
    enum State: Equatable { case waiting, confirmed, cancelled }

    private(set) var state: State = .waiting

    func finish(_ state: State) {
        if self.state == .waiting { self.state = state }
    }

    /// `true` once after the user tapped "Bestätigt": ask the bank now instead of waiting.
    func consumeConfirmation() -> Bool {
        guard state == .confirmed else { return false }
        state = .waiting
        return true
    }
}
