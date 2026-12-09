import CryptoKit
import Foundation
import MFNConformance
import MFNCore
import RoutexModels
import RoutexSettlement
import RoutexTransport
import Testing
@testable import MFNYAXI

// MARK: - Conformance

private func subject() -> ConformanceSubject {
    ConformanceSubject(
        name: "YAXIConnector (synthetic YAXI)",
        makeConnector: { Harness().connector },
        pending: .scenario(
            before: {
                Harness(backend: FakeBackend(transactions: [
                    TestValues.giroIBAN: [FakeBackend.transaction("-23.50", daysAgo: 1, status: .pending, name: "Tankstelle", purpose: "Kartenzahlung")],
                ])).connector
            },
            after: {
                Harness(backend: FakeBackend(transactions: [
                    TestValues.giroIBAN: [FakeBackend.transaction("-23.50", daysAgo: 0, status: .booked, name: "Tankstelle", purpose: "Kartenzahlung")],
                ])).connector
            }
        ),
        failures: [
            .init("Keine Freigabe, kein Presenter", expected: .authRequired(.pushConfirm(message: ""))) {
                Harness(consent: nil, presenter: nil).connector
            },
            .init("Freigabe abgebrochen", expected: .cancelled) {
                Harness(consent: nil, presenter: ScriptedPresenter(.cancel)).connector
            },
            .init("Falsche Zugangsdaten", expected: .authFailed) {
                Harness(backend: FakeBackend(fault: .invalidCredentials), consent: nil).connector
            },
            .init("Abruf braucht eine Freigabe, kein Presenter", expected: .authRequired(.pushConfirm(message: ""))) {
                Harness(backend: FakeBackend(fault: .consentExpiredOnTransactions), presenter: nil).connector
            },
            .init("Bank begrenzt Abrufe", expected: .rateLimited(retryAfter: 0)) {
                Harness(backend: FakeBackend(fault: .accessExceeded)).connector
            },
            .init("Bank nicht erreichbar", expected: .bankUnavailable) {
                Harness(backend: FakeBackend(fault: .providerDown)).connector
            },
        ],
        secrets: TestValues.secrets
    )
}

@Suite(.serialized) struct YAXIConformanceTests {
    @Test func passesConformance() async {
        let report = await ConnectorConformance.run(subject())
        #expect(report.passed, "\(report)")
        #expect(report.outcome(of: "pending → booked") == .passed)
        #expect(report.outcome(of: "since respektiert") == .passed)
    }
}

// MARK: - Connector

@Suite struct YAXIConnectorTests {
    @Test func syncWithStoredConsentNeedsNoUser() async throws {
        let harness = Harness()
        let accounts = try await harness.connector.accounts()
        #expect(accounts.map(\.type) == [.giro, .tagesgeld]) // the depot is skipped
        #expect(accounts.allSatisfy { $0.id.rawValue.hasPrefix("yaxi-") && $0.connectionID == TestValues.connection })
        #expect(accounts.first?.name == "Girokonto")
        #expect(harness.presenter?.challenges.isEmpty == true)
        // YAXI rotated the consent: the newest one is stored.
        #expect(harness.states.current?.consent == TestValues.consentB)
    }

    @Test func oneBalancesCallPerAccount() async throws {
        let harness = Harness()
        let accounts = try await harness.connector.accounts()
        for account in accounts {
            let balance = try await harness.connector.balance(for: account)
            #expect(balance.bookedCents == 123_456)
            #expect(balance.availableCents == 120_000)
        }
        #expect(harness.backend.calls.filter { $0 == "balances" }.count == accounts.count)
    }

    @Test func accountListIsReusedForADay() async throws {
        let harness = Harness()
        _ = try await harness.connector.accounts()
        _ = try await harness.connector.accounts()
        #expect(harness.backend.calls.filter { $0 == "accounts" }.count == 1)
    }

    @Test func userInSessionFollowsTheTrigger() async throws {
        let harness = Harness()
        try await AuthInteraction.$isAllowed.withValue(false) {
            _ = try await harness.connector.accounts()
        }
        let manual = Harness()
        _ = try await manual.connector.accounts()
        #expect(harness.backend.userInSession == [false])
        #expect(manual.backend.userInSession == [true])
    }

    @Test func automaticSyncNeverStartsAConsent() async throws {
        let harness = Harness(consent: nil)
        await #expect(throws: ConnectorError.self) {
            try await AuthInteraction.$isAllowed.withValue(false) {
                _ = try await harness.connector.accounts()
            }
        }
        #expect(harness.backend.calls.isEmpty)
        #expect(harness.presenter?.challenges.isEmpty == true)
    }

    @Test func newConsentPollsTheDecoupledApproval() async throws {
        let harness = Harness(backend: FakeBackend(consentScript: .decoupled(pending: 3)), consent: nil)
        let accounts = try await harness.connector.accounts()
        #expect(accounts.count == 2)
        #expect(harness.backend.calls.filter { $0 == "confirm" }.count == 4)
        #expect(harness.backend.receivedLogin == YAXILogin(userID: TestValues.userID, password: TestValues.password))
        guard case let .decoupled(message, interval)? = harness.presenter?.challenges.first else {
            Issue.record("no decoupled challenge"); return
        }
        #expect(message == YAXIConnector.defaultApprovalMessage)
        #expect(interval >= YAXIConnector.minimumPollInterval)
        #expect(harness.states.current?.consent == TestValues.consentA)
    }

    @Test func expiredConsentAsksAgainWhenTheUserIsThere() async throws {
        let backend = FakeBackend(fault: .consentExpiredOnAccounts)
        let harness = Harness(backend: backend)
        let accounts = try await harness.connector.accounts()
        #expect(accounts.count == 2)
        #expect(backend.calls.prefix(2) == ["accounts", "consent"])
    }

    // MARK: Approval while fetching (VR Bank report, 2026-12-01)

    private static func isAuthRequired(_ error: any Error) -> Bool {
        if case ConnectorError.authRequired = error { true } else { false }
    }

    @Test func transactionsWaitForTheApprovalPerAccount() async throws {
        let backend = FakeBackend()
        backend.transactionPolls = 2
        let harness = Harness(backend: backend)
        let approvals = Self.waitForSheets(backend, harness.presenter)
        let accounts = try await harness.connector.accounts()
        #expect(try await harness.connector.transactions(for: accounts[0], since: nil).count == 4)
        #expect(try await harness.connector.transactions(for: accounts[1], since: nil).count == 2)
        #expect(backend.accesses == ["consent", "consent"])
        #expect(backend.calls.filter { $0 == "confirm" }.count == 6)
        #expect(approvals.count == 2)
        #expect(harness.presenter?.challenges.count == 2)
        #expect(harness.presenter?.challenges.allSatisfy { if case .decoupled = $0 { true } else { false } } == true)
        #expect(backend.receivedLogin == nil)
        #expect(harness.states.current?.consent == TestValues.consentB)
    }

    @Test func balancesWaitForTheApproval() async throws {
        let backend = FakeBackend()
        backend.balancePolls = 2
        let harness = Harness(backend: backend)
        _ = Self.waitForSheets(backend, harness.presenter)
        let accounts = try await harness.connector.accounts()
        #expect(try await harness.connector.balance(for: accounts[0]).bookedCents == 123_456)
        #expect(backend.accesses == ["consent"])
        #expect(backend.calls.filter { $0 == "confirm" }.count == 3)
        #expect(harness.presenter?.challenges.count == 1)
        // The approval says which account's balance it is for.
        guard case let .decoupled(message, _) = harness.presenter?.challenges.first else {
            Issue.record("no approval shown")
            return
        }
        #expect(message.contains(accounts[0].name))
        #expect(harness.states.current?.dueApprovals == nil)
    }

    /// Balances and transactions of one account share the login: it goes out once per account.
    /// A bank that wants the login for both calls of an account: a login shared between them
    /// would leave the transactions waiting for an approval in every sync.
    @Test func balancesAndTransactionsEachGetTheirOwnLogin() async throws {
        let backend = FakeBackend(fault: .consentExpiredOnTransactions)
        backend.interruptsBalances = true
        backend.loginReturnsConsent = false
        let harness = Harness(backend: backend)
        let accounts = try await harness.connector.accounts()
        _ = try await harness.connector.balance(for: accounts[0])
        #expect(backend.accesses == ["consent", "login"])
        #expect(try await harness.connector.transactions(for: accounts[0], since: nil).count == 4)
        #expect(backend.accesses == ["consent", "login", "consent", "login"])
        #expect(harness.states.current?.dueApprovals == nil)
        // Never a second login for the same call.
        await #expect { _ = try await harness.connector.balance(for: accounts[0]) } throws: { Self.isAuthRequired($0) }
        #expect(backend.accesses.filter { $0 == "login" }.count == 2)
    }

    @Test func interruptedFetchRunsOnceMoreWithTheLogin() async throws {
        let backend = FakeBackend(fault: .consentExpiredOnTransactions)
        backend.transactionPolls = 1
        let harness = Harness(backend: backend)
        let accounts = try await harness.connector.accounts()
        #expect(try await harness.connector.transactions(for: accounts[0], since: nil).count == 4)
        #expect(backend.accesses == ["consent", "login"])
        #expect(backend.receivedLogin == YAXILogin(userID: TestValues.userID, password: TestValues.password))
        // The login goes with the stored consent, but without the interrupted call's session.
        #expect(backend.loginConsents == [TestValues.consentB])
        #expect(backend.sessions == [Data("s1".utf8), nil])
        #expect(!backend.calls.contains("consent"))
        #expect(harness.states.current?.consent == TestValues.consentA)
    }

    @Test func rejectedLoginWhileFetchingIsNotRetried() async throws {
        let harness = Harness(backend: FakeBackend(fault: .loginRejectedOnTransactions))
        let accounts = try await harness.connector.accounts()
        await #expect(throws: ConnectorError.authFailed) {
            _ = try await harness.connector.transactions(for: accounts[0], since: nil)
        }
        #expect(harness.backend.accesses == ["consent", "login"])
        // Even if the engine's state is lost: the same login never goes out again.
        #expect(harness.states.current?.loginMark == .rejected)
        await #expect(throws: ConnectorError.authFailed) { _ = try await harness.connector.accounts() }
        #expect(harness.backend.accesses == ["consent", "login"])
        try YAXISetup.forgetConsent(of: TestValues.connection, states: harness.states)
        #expect(harness.states.current?.loginMark == nil)
    }

    @Test func secondInterruptEndsTheFetch() async throws {
        let harness = Harness(backend: FakeBackend(fault: .alwaysInterruptedOnTransactions))
        let accounts = try await harness.connector.accounts()
        await #expect { _ = try await harness.connector.transactions(for: accounts[0], since: nil) } throws: { Self.isAuthRequired($0) }
        #expect(harness.backend.accesses == ["consent", "login"])
        // Useless consent: the user's next sync asks for a new one.
        #expect(harness.states.current?.consent == nil)
        #expect(harness.states.current?.dueApprovals == [accounts[0].id.rawValue])
    }

    @Test func interruptedFetchWithoutLoginNeedsTheUser() async throws {
        let harness = Harness(backend: FakeBackend(fault: .consentExpiredOnTransactions), login: nil)
        let accounts = try await harness.connector.accounts()
        await #expect { _ = try await harness.connector.transactions(for: accounts[0], since: nil) } throws: { Self.isAuthRequired($0) }
        #expect(harness.backend.accesses == ["consent"])
        #expect(harness.states.current?.consent == TestValues.consentB)
    }

    @Test func automaticFetchNeverAsksAndKeepsTheConsent() async throws {
        let backend = FakeBackend()
        backend.transactionPolls = 1
        let harness = Harness(backend: backend)
        try await AuthInteraction.$isAllowed.withValue(false) {
            let accounts = try await harness.connector.accounts()
            _ = try await harness.connector.balance(for: accounts[0])
            await #expect { _ = try await harness.connector.transactions(for: accounts[0], since: nil) } throws: { Self.isAuthRequired($0) }
        }
        #expect(backend.accesses == ["refresh", "refresh"])
        #expect(harness.presenter?.challenges.isEmpty == true)
        #expect(backend.receivedLogin == nil)
        #expect(harness.states.current?.consent == TestValues.consentB)
    }

    @Test func unlockNeverAsksOrLogsInAndWaitsForTheUser() async throws {
        let backend = FakeBackend(fault: .consentExpiredOnTransactions)
        let harness = Harness(backend: backend)
        try await AuthInteraction.$isUserStarted.withValue(false) {
            let accounts = try await harness.connector.accounts()
            _ = try await harness.connector.balance(for: accounts[0])
            await #expect { _ = try await harness.connector.transactions(for: accounts[0], since: nil) } throws: { Self.isAuthRequired($0) }
            // The next unlock (the sync state is idle again) does not even contact the bank.
            let calls = backend.calls.count
            await #expect { _ = try await harness.connector.accounts() } throws: { Self.isAuthRequired($0) }
            #expect(backend.calls.count == calls)
        }
        #expect(backend.accesses == ["refresh", "refresh"])
        #expect(backend.userInSession == [false, false, false])
        #expect(backend.receivedLogin == nil)
        #expect(harness.presenter?.challenges.isEmpty == true)

        // The user syncs: it works, and unlocking may sync again.
        let accounts = try await harness.connector.accounts()
        _ = try await harness.connector.transactions(for: accounts[0], since: nil)
        #expect(harness.states.current?.dueApprovals == nil)
        #expect(harness.states.current?.loginMark == nil)
    }

    /// Balances succeed, then the app locks while the transactions approval is open: the approval
    /// stays due, also with an account list that is old enough to be fetched again.
    @Test func lockDuringAnApprovalKeepsItDue() async throws {
        let backend = FakeBackend()
        backend.transactionPolls = 100_000
        let harness = Harness(backend: backend)
        let accounts = try await harness.connector.accounts()
        var state = try #require(harness.states.current)
        state.dueApprovals = [accounts[0].id.rawValue]
        try harness.states.set(state, for: TestValues.connection)
        _ = try await harness.connector.accounts()
        _ = try await harness.connector.balance(for: accounts[0])
        #expect(harness.states.current?.dueApprovals == [accounts[0].id.rawValue])

        // The second account had nothing due: stored before its approval is shown.
        let fetch = Task { try await harness.connector.transactions(for: accounts[1], since: nil) }
        while !backend.calls.contains("confirm") { await Task.yield() }
        fetch.cancel()
        _ = await fetch.result
        let due = Set(accounts.map(\.id.rawValue))
        #expect(harness.states.current?.dueApprovals == due)

        state = try #require(harness.states.current)
        state.accountsFetchedAt = .distantPast
        try harness.states.set(state, for: TestValues.connection)
        let calls = backend.calls.count
        for allowed in [true, false] {
            await AuthInteraction.$isAllowed.withValue(allowed) {
                await AuthInteraction.$isUserStarted.withValue(false) {
                    await #expect { _ = try await harness.connector.accounts() } throws: { Self.isAuthRequired($0) }
                }
            }
        }
        #expect(backend.calls.count == calls)
        #expect(backend.receivedLogin == nil)
    }

    /// Up to 0.7.1 a due balances approval covered all accounts; it is now due for each account.
    @Test func dueBalancesApprovalFromBeforeIsDueForEachAccount() async throws {
        let harness = Harness()
        let accounts = try await harness.connector.accounts()
        var state = try #require(harness.states.current)
        state.dueApprovals = ["balances"]
        try harness.states.set(state, for: TestValues.connection)
        let calls = harness.backend.calls.count
        await AuthInteraction.$isUserStarted.withValue(false) {
            await #expect { _ = try await harness.connector.accounts() } throws: { Self.isAuthRequired($0) }
        }
        #expect(harness.backend.calls.count == calls)
        #expect(harness.states.current?.dueApprovals == Set(accounts.map { "balances:\($0.id.rawValue)" }))

        // Each account's balances clear their own approval.
        _ = try await harness.connector.accounts()
        _ = try await harness.connector.balance(for: accounts[0])
        #expect(harness.states.current?.dueApprovals == ["balances:\(accounts[1].id.rawValue)"])
        _ = try await harness.connector.balance(for: accounts[1])
        #expect(harness.states.current?.dueApprovals == nil)
    }

    /// The old key with an account list that is fetched again: expanded, then kept for the listed accounts.
    @Test func dueBalancesApprovalFromBeforeSurvivesANewAccountList() async throws {
        let harness = Harness()
        let accounts = try await harness.connector.accounts()
        var state = try #require(harness.states.current)
        state.dueApprovals = ["balances"]
        state.accountsFetchedAt = .distantPast
        try harness.states.set(state, for: TestValues.connection)
        _ = try await harness.connector.accounts()
        #expect(harness.backend.calls.filter { $0 == "accounts" }.count == 2)
        #expect(harness.states.current?.dueApprovals == Set(accounts.map { "balances:\($0.id.rawValue)" }))
    }

    /// Without a stored account list the old key stays and keeps holding back automatic syncs.
    @Test func dueBalancesApprovalFromBeforeWithoutAccountsStays() async throws {
        let harness = Harness()
        var state = try #require(harness.states.current)
        state.dueApprovals = ["balances"]
        try harness.states.set(state, for: TestValues.connection)
        await AuthInteraction.$isUserStarted.withValue(false) {
            await #expect { _ = try await harness.connector.accounts() } throws: { Self.isAuthRequired($0) }
        }
        #expect(harness.backend.calls.isEmpty)
        #expect(harness.states.current?.dueApprovals == ["balances"])
    }

    @Test func olderSyncCannotSaveAfterTheCredentialsChanged() async throws {
        let backend = FakeBackend()
        backend.transactionPolls = 1
        let harness = Harness(backend: backend)
        let accounts = try await harness.connector.accounts()
        let states = harness.states
        backend.onConsentCall = { try? YAXISetup.forgetConsent(of: TestValues.connection, states: states) }
        await #expect(throws: ConnectorError.cancelled) {
            _ = try await harness.connector.transactions(for: accounts[0], since: nil)
        }
        #expect(states.current?.consent == nil)
        #expect(states.current?.dueApprovals == nil)
        #expect(!backend.calls.contains("confirm"))
    }

    @Test func approvalsSayWhatTheyAreFor() async throws {
        let backend = FakeBackend()
        backend.balancePolls = 1
        backend.transactionPolls = 1
        let harness = Harness(backend: backend)
        _ = Self.waitForSheets(backend, harness.presenter)
        let accounts = try await harness.connector.accounts()
        _ = try await harness.connector.balance(for: accounts[0])
        for account in accounts { _ = try await harness.connector.transactions(for: account, since: nil) }
        let messages = (harness.presenter?.challenges ?? []).compactMap { challenge -> String? in
            if case let .decoupled(message, _) = challenge { message } else { nil }
        }
        #expect(messages.count == 3)
        #expect(Set(messages).count == 3)
        #expect(messages.allSatisfy { $0.hasSuffix(YAXIConnector.defaultApprovalMessage) })
        #expect(messages.dropFirst().first?.contains("Girokonto") == true)
        #expect(messages.last?.contains("Tagesgeld") == true)
    }

    @Test func loginWithoutAnswerWaitsForTheUser() async throws {
        let harness = Harness(consent: nil)
        var state = try #require(harness.states.current)
        state.loginMark = .sent
        try harness.states.set(state, for: TestValues.connection)
        await AuthInteraction.$isUserStarted.withValue(false) {
            await #expect { _ = try await harness.connector.accounts() } throws: { Self.isAuthRequired($0) }
        }
        #expect(harness.backend.receivedLogin == nil)
        _ = try await harness.connector.accounts()
        #expect(harness.backend.receivedLogin != nil)
        #expect(harness.states.current?.loginMark == nil)
    }

    @Test func loginIsMarkedUnknownWhenTheBankDoesNotAnswer() async throws {
        let harness = Harness(backend: FakeBackend(fault: .providerDown), consent: nil)
        await #expect(throws: ConnectorError.bankUnavailable) { _ = try await harness.connector.accounts() }
        #expect(harness.states.current?.loginMark == .sent)
    }

    /// One login per account and sync, also if the result brings no new consent.
    @Test func loginIsSentAtMostOncePerAccountAndSync() async throws {
        let backend = FakeBackend(fault: .consentExpiredOnTransactions)
        backend.loginReturnsConsent = false
        let harness = Harness(backend: backend)
        let accounts = try await harness.connector.accounts()
        for account in accounts { _ = try await harness.connector.transactions(for: account, since: nil) }
        #expect(backend.accesses == ["consent", "login", "consent", "login"])
        await #expect { _ = try await harness.connector.transactions(for: accounts[0], since: nil) } throws: { Self.isAuthRequired($0) }
        #expect(backend.accesses.filter { $0 == "login" }.count == 2)
    }

    @Test func periodFallbackDoesNotSendTheLoginAgain() async throws {
        let backend = FakeBackend(fault: .interruptedAndLongPeriodRefused)
        let harness = Harness(backend: backend)
        let accounts = try await harness.connector.accounts()
        await #expect { _ = try await harness.connector.transactions(for: accounts[0], since: nil) } throws: { Self.isAuthRequired($0) }
        #expect(backend.accesses == ["consent", "login", "consent"])
        #expect(harness.states.current?.refusedDays == [accounts[0].id.rawValue: YAXIConnector.firstImportDays])

        // The user's next sync starts with the short period and gets through.
        _ = try await harness.connector.accounts()
        #expect(try await harness.connector.transactions(for: accounts[0], since: nil).count == 4)
        #expect(backend.accesses == ["consent", "login", "consent", "consent", "login"])
    }

    /// One account's refused period limits neither another account nor a shorter period of its own.
    @Test func refusedPeriodOnlyCountsForItsAccountAndLength() async throws {
        let backend = FakeBackend()
        let harness = Harness(backend: backend)
        let accounts = try await harness.connector.accounts()
        var state = try #require(harness.states.current)
        state.refusedDays = [accounts[0].id.rawValue: YAXIConnector.firstImportDays]
        try harness.states.set(state, for: TestValues.connection)
        _ = try await harness.connector.accounts()

        let today = BankDay(Date())
        let since = today.adding(days: -120)
        _ = try await harness.connector.transactions(for: accounts[0], since: nil)
        _ = try await harness.connector.transactions(for: accounts[0], since: since.startDate)
        _ = try await harness.connector.transactions(for: accounts[1], since: nil)
        #expect(backend.requestedFrom == [
            today.adding(days: -YAXIConnector.fallbackDays), since, today.adding(days: -YAXIConnector.firstImportDays),
        ])
    }

    @Test func cancelledSyncDoesNotSendTheLogin() async throws {
        let backend = FakeBackend(fault: .consentExpiredOnTransactions)
        let harness = Harness(backend: backend)
        let accounts = try await harness.connector.accounts()
        backend.onConsentCall = { withUnsafeCurrentTask { $0?.cancel() } }
        let fetch = Task { try await harness.connector.transactions(for: accounts[0], since: nil) }
        await #expect(throws: ConnectorError.cancelled) { _ = try await fetch.value }
        #expect(backend.accesses == ["consent"])
        #expect(harness.states.current?.loginMark == nil)
    }

    /// The bank approves only once the sheet of this approval is up.
    private static func waitForSheets(_ backend: FakeBackend, _ presenter: ScriptedPresenter?) -> Counter {
        let counter = Counter()
        backend.beforeApproved = {
            let expected = counter.next()
            for _ in 0..<500 where (presenter?.challenges.count ?? 0) < expected {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        return counter
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

    @Test func cancelledApprovalEndsTheFetchAndKeepsTheConsent() async throws {
        let backend = FakeBackend()
        backend.transactionPolls = 100_000
        let harness = Harness(backend: backend, presenter: ScriptedPresenter(.cancel))
        let accounts = try await harness.connector.accounts()
        await #expect(throws: ConnectorError.cancelled) {
            _ = try await harness.connector.transactions(for: accounts[0], since: nil)
        }
        #expect(backend.accesses == ["consent"])
        #expect(harness.states.current?.consent == TestValues.consentB)
    }

    @Test func approvalTimeoutWhileFetchingLeavesItDue() async throws {
        /// Every look at the clock is a minute later.
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var date = Date()
            func next() -> Date { lock.withLock { date += 60; return date } }
        }
        let clock = Clock()
        let backend = FakeBackend()
        backend.transactionPolls = 100_000
        let harness = Harness(backend: backend, now: { clock.next() })
        let accounts = try await harness.connector.accounts()
        await #expect { _ = try await harness.connector.transactions(for: accounts[0], since: nil) } throws: { Self.isAuthRequired($0) }
        #expect(backend.calls.filter { $0 == "confirm" }.count < 10)
        #expect(backend.accesses == ["consent"])
        #expect(harness.states.current?.consent == TestValues.consentB)
        #expect(harness.states.current?.dueApprovals == [accounts[0].id.rawValue])
        let calls = backend.calls.count
        await AuthInteraction.$isUserStarted.withValue(false) {
            await #expect { _ = try await harness.connector.accounts() } throws: { Self.isAuthRequired($0) }
        }
        #expect(backend.calls.count == calls)
    }

    @Test func tanEntry() async throws {
        let harness = Harness(backend: FakeBackend(consentScript: .tan), consent: nil)
        _ = try await harness.connector.accounts()
        #expect(harness.backend.receivedAnswers == [.text(TestValues.tan)])
        guard case let .code(prompt, length)? = harness.presenter?.challenges.first else { Issue.record("no code challenge"); return }
        #expect(prompt == "Bitte TAN eingeben")
        #expect(length == 6)
    }

    @Test func redirectUsesTheWebLogin() async throws {
        let harness = Harness(backend: FakeBackend(consentScript: .redirect), consent: nil)
        _ = try await harness.connector.accounts()
        guard case let .webLogin(request)? = harness.presenter?.challenges.first else { Issue.record("no web login"); return }
        #expect(request.url.host() == "bank.example")
        #expect(request.completion == .urlPrefix(RoutexBackend.redirectURI))
    }

    @Test func choiceOfTANMethod() async throws {
        let harness = Harness(backend: FakeBackend(consentScript: .choice), consent: nil)
        _ = try await harness.connector.accounts()
        guard case let .choice(prompt, options)? = harness.presenter?.challenges.first else { Issue.record("no choice"); return }
        #expect(prompt == "Verfahren wählen")
        #expect(options.map(\.key) == ["a", "b"])
        #expect(harness.backend.receivedAnswers == [.text("b")])
    }

    @Test func pinAskedInADialogIsMasked() async throws {
        let harness = Harness(backend: FakeBackend(consentScript: .pin), consent: nil)
        _ = try await harness.connector.accounts()
        guard case let .secret(prompt, _)? = harness.presenter?.challenges.first else { Issue.record("no secret field"); return }
        #expect(prompt == "PIN eingeben")
    }

    @Test func approvalComesBackWhenConfirmedTooEarly() async throws {
        let harness = Harness(backend: FakeBackend(consentScript: .earlyConfirm), consent: nil, presenter: ScriptedPresenter(.confirmAtOnce))
        _ = try await harness.connector.accounts()
        let shown = harness.presenter?.challenges.filter { if case .decoupled = $0 { true } else { false } }.count ?? 0
        #expect(shown >= 2, "the sheet is shown again while the bank still waits")
    }

    @Test func photoTAN() async throws {
        let harness = Harness(backend: FakeBackend(consentScript: .photoTAN), consent: nil)
        _ = try await harness.connector.accounts()
        guard case let .imageCode(_, length, image)? = harness.presenter?.challenges.first else { Issue.record("no image code"); return }
        #expect(length == 0)
        #expect(image.mimeType == "image/png")
        #expect(image.physicalWidthMM == nil)
        #expect(harness.backend.receivedAnswers == [.text(TestValues.tan)])
    }

    @Test func chipTANOpticIsShownAtTheGeneratorsWidth() async throws {
        let harness = Harness(backend: FakeBackend(consentScript: .flicker), consent: nil)
        _ = try await harness.connector.accounts()
        guard case let .imageCode(_, _, image)? = harness.presenter?.challenges.first else { Issue.record("no image code"); return }
        #expect(image.physicalWidthMM == 62.5)
    }

    @Test func firstImportFallsBackWhenTheBankRefusesTheLongPeriod() async throws {
        let harness = Harness(backend: FakeBackend(fault: .periodOutOfBoundsBeyond(days: 90)))
        let accounts = try await harness.connector.accounts()
        let transactions = try await harness.connector.transactions(for: accounts[0], since: nil)
        #expect(transactions.count == 4)
        #expect(harness.backend.calls.filter { $0 == "transactions" }.count == 2)
    }

    @Test func automaticSyncsPauseNearTheFreeLimit() async throws {
        let harness = Harness(usedCalls: 900)
        await #expect(throws: ConnectorError.self) {
            try await AuthInteraction.$isAllowed.withValue(false) { _ = try await harness.connector.accounts() }
        }
        // Also after unlocking.
        await #expect(throws: ConnectorError.self) {
            try await AuthInteraction.$isUserStarted.withValue(false) { _ = try await harness.connector.accounts() }
        }
        #expect(harness.backend.calls.isEmpty)
        // The user may still sync.
        _ = try await harness.connector.accounts()
        #expect(harness.backend.calls == ["accounts"])
    }

    /// A sync costs two calls per account: an automatic one that would reach the pause does not start.
    @Test func automaticSyncThatWouldReachThePauseDoesNotStart() async throws {
        let harness = Harness(usedCalls: 896)
        let accounts = try await harness.connector.accounts() // two accounts: four calls a sync
        await #expect(throws: ConnectorError.self) {
            try await AuthInteraction.$isUserStarted.withValue(false) { _ = try await harness.connector.accounts() }
        }
        // The user's own sync goes on.
        _ = try await harness.connector.balance(for: accounts[0])
        #expect(harness.backend.calls.filter { $0 == "balances" }.count == 1)
    }

    /// A first automatic sync knows its accounts only after the list arrived; the list costs a call too.
    @Test func automaticSyncCountsTheAccountList() async throws {
        let harness = Harness(usedCalls: 899)
        await #expect(throws: ConnectorError.self) {
            try await AuthInteraction.$isUserStarted.withValue(false) { _ = try await harness.connector.accounts() }
        }
        #expect(harness.backend.calls.isEmpty)
        let first = Harness(usedCalls: 897)
        await #expect(throws: ConnectorError.self) {
            try await AuthInteraction.$isUserStarted.withValue(false) { _ = try await first.connector.accounts() }
        }
        #expect(first.backend.calls == ["accounts"])
    }

    /// The bank must not end up half updated: a started automatic sync finishes its accounts.
    @Test func startedAutomaticSyncIsNotStoppedBetweenAccounts() async throws {
        let harness = Harness(usedCalls: 895)
        let accounts = try await harness.connector.accounts()
        try await AuthInteraction.$isUserStarted.withValue(false) {
            _ = try await harness.connector.accounts()
            harness.usage.record(10)
            for account in accounts { _ = try await harness.connector.balance(for: account) }
        }
        #expect(harness.backend.calls.filter { $0 == "balances" }.count == 2)
    }

    @Test func usageCountsPerMonth() {
        final class Box: @unchecked Sendable { var date = Date(timeIntervalSince1970: 1_795_000_000) } // 2026-11
        let box = Box()
        let usage = YAXIUsage(defaults: UserDefaults(suiteName: "yaxi-usage-\(UUID().uuidString)") ?? .standard, now: { box.date })
        usage.record(3)
        #expect(usage.thisMonth == 3)
        #expect(!usage.pausesAutomaticSyncs)
        #expect(usage.pausesAutomaticSyncs(needing: 897))
        usage.record(897)
        #expect(usage.pausesAutomaticSyncs)
        #expect(usage.untilNextMonth > 0)
        box.date += 40 * 24 * 60 * 60
        #expect(usage.thisMonth == 0)
    }

    @Test func missingKeyAsksForSettings() async throws {
        struct NoKey: YAXIKeyStore {
            func key() throws -> YAXIAPIKey? { nil }
            func set(_ key: YAXIAPIKey) throws {}
            func delete() throws {}
        }
        let states = MemoryStateStore(YAXIConnectionState(bank: TestValues.bank, bankName: "Testbank", consent: TestValues.consentA))
        let connector = YAXIConnector(connectionID: TestValues.connection, presenter: nil, keyStore: NoKey(), states: states, login: { nil })
        await #expect(throws: ConnectorError.self) { _ = try await connector.accounts() }
    }
}

// MARK: - Mapping

@Suite struct YAXIMapperTests {
    @Test func accountTypes() {
        let mapped = FakeBackend.accounts.compactMap { YAXIMapper.account($0, connection: TestValues.connection) }
        #expect(mapped.map(\.account.type) == [.giro, .tagesgeld])
        let card = YAXIMapper.account(RXAccount(maskedPan: "4111 XXXX XXXX 4321", currency: "eur", name: "Visa", type: .card), connection: TestValues.connection)
        #expect(card?.account.type == .card)
        #expect(card?.account.cardLast4 == "4321")
        #expect(card?.account.currency == "EUR")
        #expect(card?.reference == "maskedPan:4111 XXXX XXXX 4321")
    }

    /// An account without type and IBAN, only a number.
    @Test func accountWithoutTypeIsGiro() {
        let space = YAXIMapper.account(RXAccount(iban: nil, number: "space-1", currency: "EUR", name: "Urlaub", type: nil), connection: TestValues.connection)
        #expect(space?.account.type == .giro)
        #expect(space?.account.name == "Urlaub")
        #expect(space?.account.iban == nil)
        #expect(space?.reference == "number:space-1")
    }

    @Test func accountIDIsStableAndOpaque() {
        let a = YAXIMapper.accountID(connection: TestValues.connection, reference: "iban:" + TestValues.giroIBAN)
        let b = YAXIMapper.accountID(connection: TestValues.connection, reference: "iban:" + TestValues.giroIBAN)
        #expect(a == b)
        #expect(!a.rawValue.contains(TestValues.giroIBAN))
    }

    @Test func outgoingTransaction() throws {
        let account = try #require(YAXIMapper.account(FakeBackend.accounts[0], connection: TestValues.connection)).account
        let source = RXTransaction(
            bookingDate: try ISODate("2026-11-20"), valueDate: try ISODate("2026-11-19"), status: .paid,
            endToEndID: "NOTPROVIDED", mandateID: "M-1", creditorID: "DE98ZZZ09999999999",
            amount: Amount(amount: Decimal(string: "-1234.5") ?? 0, currency: "eur"),
            creditor: RoutexModels.Party(name: "Stadtwerke", iban: "de00 9876 5432 0000 0000 03"), debtor: RoutexModels.Party(name: "Ich"),
            remittanceInformation: ["Abschlag ", "November"]
        )
        let mapped = try YAXIMapper.transaction(source, account: account)
        #expect(mapped.status == .booked)
        #expect(mapped.amountCents == -123_450)
        #expect(mapped.currency == "EUR")
        #expect(mapped.counterpartName == "Stadtwerke")
        #expect(mapped.counterpartIBAN == TestValues.counterpartIBAN)
        #expect(mapped.purpose == "Abschlag November")
        #expect(mapped.eref == nil)
        #expect(mapped.mref == "M-1")
        #expect(mapped.bookingDate == BankDay(iso: "2026-11-20"))
        #expect(mapped.valueDate == BankDay(iso: "2026-11-19"))
        #expect(mapped.externalID == nil) // M0: DKB sends no IDs, the fingerprint decides
    }

    @Test func reversalPointsToTheOriginalCounterpart() throws {
        let account = try #require(YAXIMapper.account(FakeBackend.accounts[0], connection: TestValues.connection)).account
        // A returned direct debit: money comes back, the parties are those of the original debit.
        let source = RXTransaction(bookingDate: try ISODate("2026-11-20"), status: .booked, amount: Amount(amount: 30, currency: "EUR"),
                                   reversal: true, creditor: RoutexModels.Party(name: "Fitnessstudio"), debtor: RoutexModels.Party(name: "Ich"))
        #expect(try YAXIMapper.transaction(source, account: account).counterpartName == "Fitnessstudio")
    }

    @Test func pendingAndCancelled() throws {
        let account = try #require(YAXIMapper.account(FakeBackend.accounts[0], connection: TestValues.connection)).account
        let pending = try YAXIMapper.transaction(FakeBackend.transaction("-5.00", daysAgo: 0, status: .pending), account: account)
        #expect(pending.status == .pending)
        #expect(pending.bookingDate == nil)
        let cancelled = try YAXIMapper.transaction(FakeBackend.transaction("-5.00", daysAgo: 0, status: .canceled), account: account)
        #expect(cancelled.status == .cancelled)
    }

    @Test func foreignCurrency() throws {
        let account = try #require(YAXIMapper.account(FakeBackend.accounts[0], connection: TestValues.connection)).account
        let source = RXTransaction(valueDate: try ISODate("2026-11-20"), status: .booked,
                                   amount: Amount(amount: Decimal(string: "-9.37") ?? 0, currency: "EUR"),
                                   originalAmount: Amount(amount: Decimal(string: "-10.00") ?? 0, currency: "USD"))
        let mapped = try YAXIMapper.transaction(source, account: account)
        #expect(mapped.originalAmountCents == -1_000)
        #expect(mapped.originalCurrency == "USD")
        #expect(mapped.bookingDate == BankDay(iso: "2026-11-20"))
    }

    /// One account per balances call: a single entry is that account, even under another identifier.
    @Test func singleBalanceEntryUnderAnotherIdentifier() throws {
        let known = try #require(YAXIMapper.account(FakeBackend.accounts[0], connection: TestValues.connection))
        let other = AccountReference(id: .number("987654"))
        let amounts = [RoutexModels.Balance(amount: Decimal(string: "12.34") ?? 0, currency: "EUR", balanceType: .booked)]
        let single = RXBalances(balances: [AccountBalances(account: other, balances: amounts)])
        #expect(try YAXIMapper.balance(single, for: known, asOf: Date()).bookedCents == 1_234)
        let two = RXBalances(balances: [AccountBalances(account: other, balances: amounts),
                                        AccountBalances(account: AccountReference(id: .number("1")), balances: amounts)])
        #expect(throws: ConnectorError.self) { try YAXIMapper.balance(two, for: known, asOf: Date()) }
        // Not another currency's account.
        let dollars = RXBalances(balances: [AccountBalances(account: AccountReference(id: .number("987654"), currency: "USD"), balances: amounts)])
        #expect(throws: ConnectorError.self) { try YAXIMapper.balance(dollars, for: known, asOf: Date()) }
    }

    @Test func balanceWithOnlyAvailableAmounts() throws {
        // C24 over YAXI: two `Available` readings, no `Booked`.
        let known = try #require(YAXIMapper.account(FakeBackend.accounts[0], connection: TestValues.connection))
        let reference = try #require(YAXIMapper.accountReference(known))
        let balances = RXBalances(balances: [AccountBalances(account: reference, balances: [
            RoutexModels.Balance(amount: Decimal(string: "1500.00")!, currency: "EUR", balanceType: .available, creditLimitIncluded: true),
            RoutexModels.Balance(amount: Decimal(string: "500.00")!, currency: "EUR", balanceType: .available, creditLimitIncluded: false),
        ])])
        let balance = try YAXIMapper.balance(balances, for: known, asOf: Date())
        #expect(balance.bookedCents == 50_000)
        #expect(balance.availableCents == 150_000)

        let plain = RXBalances(balances: [AccountBalances(account: reference, balances: [
            RoutexModels.Balance(amount: Decimal(string: "42.10")!, currency: "EUR", balanceType: .available),
            RoutexModels.Balance(amount: Decimal(string: "42.10")!, currency: "EUR", balanceType: .available),
        ])])
        #expect(try YAXIMapper.balance(plain, for: known, asOf: Date()).bookedCents == 4_210)
    }

    @Test func centsAreExact() throws {
        #expect(try YAXIMapper.cents(Decimal(string: "0.1")!, context: "t") == 10)
        #expect(try YAXIMapper.cents(Decimal(string: "-1234.50")!, context: "t") == -123_450)
        #expect(try YAXIMapper.cents(Decimal(string: "12.3400")!, context: "t") == 1_234)
        #expect(throws: ConnectorError.self) { try YAXIMapper.cents(Decimal(string: "1.005")!, context: "t") }
    }

    @Test func undatedTransactionIsAFormatChange() throws {
        let account = try #require(YAXIMapper.account(FakeBackend.accounts[0], connection: TestValues.connection)).account
        let source = RXTransaction(status: .booked, amount: Amount(amount: 1, currency: "EUR"))
        #expect(throws: ConnectorError.self) { try YAXIMapper.transaction(source, account: account) }
    }

    /// C24: pending transactions come without any date.
    @Test func undatedPendingTransactionIsToday() throws {
        let account = try #require(YAXIMapper.account(FakeBackend.accounts[0], connection: TestValues.connection)).account
        let today = try #require(BankDay(iso: "2026-11-26"))
        let source = RXTransaction(status: .pending, amount: Amount(amount: -12, currency: "EUR"))
        let mapped = try YAXIMapper.transaction(source, account: account, today: today)
        #expect(mapped.valueDate == today)
        #expect(mapped.bookingDate == nil)
        #expect(mapped.status == .pending)
    }

    @Test func logoURLsStayOnTheLogoService() {
        #expect(YAXILogos.url(for: "revolut")?.absoluteString == "https://logos.yaxi.tech/banks/revolut-128.png")
        #expect(YAXILogos.url(for: "ing", variant: .mask)?.absoluteString == "https://logos.yaxi.tech/banks/ing-mask-128.png")
        #expect(YAXILogos.manifestURL?.host() == YAXILogos.host)
        for bad in ["", "../x", "a/b", "_default", ".hidden", "a b", "ü", String(repeating: "a", count: 81), "x?y=1"] {
            #expect(YAXILogos.url(for: bad) == nil, "\(bad)")
        }
        #expect(YAXILogos.isPNG(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0])))
        #expect(!YAXILogos.isPNG(Data("<svg>".utf8)))
    }

    /// YAXI's logos are maskable: the list says which file to fill and the bank's colour.
    @Test func logoListGivesMaskAndColour() throws {
        let json = """
        {"$schema": "manifest.schema.json",
         "ing": {"files": {"png-128": "ing-128.png", "png-mask-128": "../evil.png"}, "primaryColor": "#ff6200"},
         "dkb": {"files": {"png-128": "dkb-128.png"}, "primaryColor": "#148dea"},
         "commerz": {"files": {"png-128": "commerz-128.png"}, "primaryColor": "#ffd701"},
         "1822direkt": {"files": {"png-128": "a.png", "png-mask-128": "b.png"}, "primaryColor": "#003854"},
         "nocolour": {"files": {"png-128": "x.png"}, "primaryColor": "orange"},
         "nofile": {"files": {"svg": "x.svg"}, "primaryColor": "#000000"},
         "../x": {"files": {"png-128": "x.png"}, "primaryColor": "#000000"}}
        """
        let entries = YAXILogos.entries(fromManifest: Data(json.utf8))
        #expect(Set(entries.keys) == ["ing", "dkb", "commerz", "1822direkt"])
        #expect(entries["ing"]?.hasMask == true)
        #expect(entries["dkb"]?.hasMask == false)
        let orange = try #require(entries["ing"]?.colour)
        #expect(orange.red == 1 && abs(orange.green - 98.0 / 255) < 0.001 && orange.blue == 0)
        // White on the bank's colour, black only on a really light one.
        #expect(entries["commerz"]?.colour.isLight == true)
        #expect(!orange.isLight)
        #expect(entries["dkb"]?.colour.isLight == false)
        #expect(YAXILogo.Colour(hex: "#e2001a")?.isLight == false) // Sparkasse red
        #expect(entries["1822direkt"]?.colour.isLight == false)
        #expect(YAXILogo.Colour(hex: "#000000")?.isLight == false)
        #expect(YAXILogos.entries(fromManifest: Data("[]".utf8)).isEmpty)
        // File names never come from the list.
        let directory = URL(fileURLWithPath: "/tmp/cache")
        #expect(YAXILogos.file(for: "ing", variant: .mask, in: directory).lastPathComponent == "yaxi-ing@mask-128.png")
        // An ID that ends like a mask file is still its own file.
        #expect(YAXILogos.file(for: "ing-mask", variant: .regular, in: directory).lastPathComponent == "yaxi-ing-mask@128.png")
    }

    @Test func bankTextIsCleaned() {
        #expect(YAXIConnector.displayText("Bitte\u{202E} bestätigen\n") == "Bitte bestätigen")
    }
}

// MARK: - Tickets, keys, results

@Suite struct YAXISecurityTests {
    static let secret = Data((0..<64).map { UInt8($0) })

    static func jwt(alg: String = "HS256", ticket: UUID, secret: Data = secret) -> String {
        func b64(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let header = b64(Data(#"{"alg":"\#(alg)","typ":"JWT"}"#.utf8))
        let payload = b64(Data(#"{"data":{"data":[],"ticketId":"\#(ticket.uuidString.lowercased())","timestamp":"2026-11-25T10:00:00Z"}}"#.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data("\(header).\(payload)".utf8), using: SymmetricKey(data: secret))
        return "\(header).\(payload).\(b64(Data(mac)))"
    }

    @Test func verifiesSignatureAndTicket() throws {
        let ticket = UUID()
        let payload = try YAXIResultVerifier.verifiedPayload(Self.jwt(ticket: ticket), secret: Self.secret, ticketID: ticket)
        let result = try JSONDecoder().decode(AccountsResult.self, from: payload)
        #expect(result.ticketID == ticket)
        #expect(result.data.isEmpty)
    }

    /// Transactions pass the same check; their amounts are strings and stay exact.
    @Test func verifiedTransactionsKeepTheirAmounts() throws {
        let ticket = UUID()
        func b64(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let item = String(decoding: try JSONEncoder().encode(FakeBackend.transaction("-1234567.89", daysAgo: 1)), as: UTF8.self)
        let signed = b64(Data(#"{"alg":"HS256"}"#.utf8)) + "."
            + b64(Data(#"{"data":{"data":[\#(item)],"ticketId":"\#(ticket.uuidString.lowercased())","timestamp":"2026-11-25T10:00:00Z"}}"#.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(signed.utf8), using: SymmetricKey(data: Self.secret))
        let payload = try YAXIResultVerifier.verifiedPayload("\(signed).\(b64(Data(mac)))", secret: Self.secret, ticketID: ticket)
        let result = try JSONDecoder().decode(TransactionsResult.self, from: payload)
        #expect(result.data?.first?.amount.amount == Decimal(string: "-1234567.89"))
    }

    @Test func rejectsForgedOrForeignResults() {
        let ticket = UUID()
        #expect(throws: YAXIResultVerifier.Failure.signature) {
            try YAXIResultVerifier.verifiedPayload(Self.jwt(ticket: ticket, secret: Data(repeating: 7, count: 64)), secret: Self.secret, ticketID: ticket)
        }
        #expect(throws: YAXIResultVerifier.Failure.ticket) {
            try YAXIResultVerifier.verifiedPayload(Self.jwt(ticket: ticket), secret: Self.secret, ticketID: UUID())
        }
        #expect(throws: YAXIResultVerifier.Failure.algorithm) {
            try YAXIResultVerifier.verifiedPayload(Self.jwt(alg: "none", ticket: ticket), secret: Self.secret, ticketID: ticket)
        }
        #expect(throws: YAXIResultVerifier.Failure.malformed) {
            try YAXIResultVerifier.verifiedPayload("abc", secret: Self.secret, ticketID: ticket)
        }
    }

    @Test func apiKeyFormatAndRedaction() throws {
        let secret = Self.secret.base64EncodedString()
        let key = try YAXIAPIKey(keyID: " api-key-00000000-test ", base64Secret: secret, environment: .integration)
        #expect(key.keyID == "api-key-00000000-test")
        #expect(key.secret == Self.secret)
        #expect(!key.description.contains(secret) && !"\(key)".contains("api-key"))
        #expect(throws: YAXIAPIKey.Problem.keyIDFormat) { try YAXIAPIKey(keyID: "client-123", base64Secret: secret, environment: .production) }
        #expect(throws: YAXIAPIKey.Problem.secretFormat) { try YAXIAPIKey(keyID: "api-key-1", base64Secret: "not base64!", environment: .production) }
    }

    @Test func ticketsAreIssuedLocally() throws {
        let key = try YAXIAPIKey(keyID: "api-key-00000000-test", base64Secret: Self.secret.base64EncodedString(), environment: .integration)
        let tickets = try YAXITickets(key: key)
        let ticket = try tickets.transactions(account: AccountReference(id: .iban(TestValues.giroIBAN)), from: try ISODate("2026-01-01"))
        #expect(ticket.raw.split(separator: ".").count == 3)
    }

    @Test func errorMapping() {
        #expect(YAXIErrors.map(RoutexError.interruptError) == .consentNeeded)
        #expect(YAXIErrors.map(RoutexError.periodOutOfBounds(userMessage: nil)) == .periodOutOfBounds)
        #expect(YAXIErrors.map(RoutexError.invalidCredentials(userMessage: "x")) == .connector(.authFailed))
        #expect(YAXIErrors.map(RoutexError.accessExceeded(userMessage: nil)) == .connector(.rateLimited(retryAfter: YAXIErrors.accessExceededRetry)))
        #expect(YAXIErrors.map(RoutexError.canceled) == .connector(.cancelled))
        #expect(YAXIErrors.map(RoutexError.unrecognizedResponse(status: 502, text: "")) == .connector(.bankUnavailable))
        #expect(YAXIErrors.map(URLError(.notConnectedToInternet)) == .connector(.bankUnavailable))
        #expect(YAXIErrors.map(CancellationError()) == .connector(.cancelled))
        // What YAXI's transport really throws.
        #expect(YAXIErrors.map(HTTPError.transportFailure(underlying: URLError(.networkConnectionLost))) == .connector(.bankUnavailable))
        #expect(YAXIErrors.map(HTTPError.transportFailure(underlying: URLError(.cancelled))) == .connector(.cancelled))
        #expect(YAXIErrors.map(HTTPError.transportFailure(underlying: CancellationError())) == .connector(.cancelled))
        #expect(YAXIErrors.map(HTTPError.noResponse) == .connector(.bankUnavailable))
        // Key settlement: only a busy or broken service is temporary, everything else stays blocked.
        func settlement(_ reason: String) -> YAXIFailure { YAXIErrors.map(KeySettlementError.malformedResponse(reason: reason)) }
        let blocked = YAXIFailure.connector(.formatChanged(detail: "yaxi attestation"))
        #expect(settlement("settlement HTTP 429: x") == .connector(.rateLimited(retryAfter: YAXIErrors.accessExceededRetry)))
        #expect(settlement("settlement HTTP 503: x") == .connector(.bankUnavailable))
        #expect(settlement("settlement HTTP 403: 503") == blocked)
        #expect(settlement("settlement HTTP 5030: x") == blocked)
        #expect(settlement("HTTP 503: x") == blocked)
        #expect(YAXIErrors.map(KeySettlementError.measurementMismatch) == blocked)
    }
}

/// MFN never moves money: no code in the package may even name a service that does.
@Suite struct ReadOnlyGuardTests {
    @Test func noPaymentServiceInSources() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/MFNYAXI")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        let forbidden = ["transfer(", "Transfer", "collectPayment", "CollectPayment", "standingOrders", "StandingOrders"]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for word in forbidden {
                #expect(!text.contains(word), "\(file.lastPathComponent) names \(word)")
            }
        }
    }
}

/// What counts as a YAXI call (YAXI, 2026-12): a returned result, never a `confirm` or `respond` step.
@Suite struct YAXIUsageCountingTests {
    private func backend() throws -> (RoutexBackend, YAXIUsage, AccountsTicket) {
        let usage = YAXIUsage(defaults: UserDefaults(suiteName: "yaxi-count-\(UUID().uuidString)") ?? .standard)
        let key = try YAXIAPIKey(keyID: "api-key-00000000-test", base64Secret: YAXISecurityTests.secret.base64EncodedString(), environment: .integration)
        return (try RoutexBackend(key: key, usage: usage), usage, try YAXITickets(key: key).accounts())
    }

    private static let poll = Dialog(input: .confirmation(context: ConfirmationContext(Data([1])), pollingDelay: 1))

    @Test func approvalStepsDoNotCountTheResultCountsOnce() async throws {
        let (backend, usage, ticket) = try backend()
        let polls = YAXIConnectorTests.Counter()
        let result = Response<AccountsResult>.result(.init(authenticated: Authenticated(jwt: YAXISecurityTests.jwt(ticket: ticket.id))))
        let first = try await backend.step(
            Response<AccountsResult>.dialog(Self.poll), ticket: ticket,
            confirm: { _ in polls.next() < 3 ? .dialog(Self.poll) : result },
            respond: { _, _ in result },
            payload: { $0.data })
        #expect(usage.thisMonth == 0)
        var step = first
        while case let .dialog(_, next) = step { step = try await next(.confirmed) }
        guard case let .done(outcome) = step else { Issue.record("not done"); return }
        #expect(outcome.payload.isEmpty)
        #expect(usage.thisMonth == 1)
    }

    @Test func callWithoutTheUserCountsItsResult() async throws {
        let (backend, usage, _) = try backend()
        #expect(try await backend.counted { 1 } == 1)
        #expect(usage.thisMonth == 1)
        // No result: an error of YAXI or of the connection.
        await #expect(throws: RoutexError.self) { _ = try await backend.counted { throw RoutexError.interruptError } }
        await #expect(throws: URLError.self) { _ = try await backend.counted { throw URLError(.timedOut) } }
        #expect(usage.thisMonth == 1)
        // YAXI answered, the client could not read it.
        await #expect(throws: DecodingError.self) {
            _ = try await backend.counted { try JSONDecoder().decode(Int.self, from: Data("x".utf8)) }
        }
        #expect(usage.thisMonth == 2)
    }

    @Test func aRejectedResultStillCounts() async throws {
        let (backend, usage, ticket) = try backend()
        let forged = Response<AccountsResult>.result(.init(authenticated: Authenticated(jwt: YAXISecurityTests.jwt(ticket: ticket.id, secret: Data(repeating: 7, count: 64)))))
        await #expect(throws: (any Error).self) {
            _ = try await backend.step(forged, ticket: ticket, confirm: { _ in forged }, respond: { _, _ in forged }, payload: { $0.data })
        }
        #expect(usage.thisMonth == 1)
    }
}
