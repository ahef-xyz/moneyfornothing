import Foundation
import MFNCore
import Testing
@testable import MFN

/// Selecting opens the inspector until the user closes it.
@MainActor
@Suite(.serialized)
struct InspectorTests {
    /// Runs with the preference unset and puts back what was there (the tests share the app's defaults).
    private func withCleanPreference(_ body: () -> Void) {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: AppModel.inspectorClosedKey)
        defaults.removeObject(forKey: AppModel.inspectorClosedKey)
        defer { defaults.set(saved, forKey: AppModel.inspectorClosedKey) }
        body()
    }

    @Test func selectingOpensByDefault() {
        withCleanPreference {
            let model = Fixture.model()
            model.selectedTransactionIDs = ["t-1"]
            #expect(model.showsInspector)

            let depot = Fixture.model()
            depot.selectedPositionISIN = "position-1"
            #expect(depot.showsInspector)
        }
    }

    @Test func staysClosedOnceTheUserClosedIt() {
        withCleanPreference {
            let model = Fixture.model()
            model.lock.unlockForTesting()
            model.selectedTransactionIDs = ["t-1"]
            model.inspectorShownByUser = false
            model.selectedTransactionIDs = ["t-2"]
            model.selectedPositionISIN = "position-1"
            #expect(!model.showsInspector)

            // Also after a restart.
            let next = Fixture.model()
            next.selectedTransactionIDs = ["t-1"]
            #expect(!next.showsInspector)
        }
    }

    @Test func reopeningRestoresOpeningOnSelection() {
        withCleanPreference {
            let model = Fixture.model()
            model.lock.unlockForTesting()
            model.selectedTransactionIDs = ["t-1"]
            model.inspectorShownByUser = false
            #expect(UserDefaults.standard.bool(forKey: AppModel.inspectorClosedKey))
            model.inspectorShownByUser = true
            #expect(model.showsInspector)

            let next = Fixture.model()
            next.selectedTransactionIDs = ["t-1"]
            #expect(next.showsInspector)
        }
    }

    /// The window going away while locked may write "closed" through the binding.
    @Test func closingWhileLockedIsNoChoice() {
        withCleanPreference {
            let model = Fixture.model()
            #expect(model.lock.isLocked)
            model.selectedTransactionIDs = ["t-1"]
            model.inspectorShownByUser = false
            #expect(UserDefaults.standard.object(forKey: AppModel.inspectorClosedKey) == nil)
        }
    }
}
