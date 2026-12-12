import Foundation
import XCTest
@testable import Ghostype

final class LlamaModelLoadingModeTests: XCTestCase {
    func testFreshInstallKeepsExistingMlockBehavior() {
        let defaults = makeDefaults()

        XCTAssertEqual(LlamaModelLoadingMode.preferred(from: defaults), .mmapAndMlock)
        XCTAssertEqual(LlamaRuntimeConfiguration.default.modelLoadingMode, .mmapAndMlock)
    }

    func testSavedMmapOnlyChoiceIsReadAtStartup() {
        let defaults = makeDefaults()
        defaults.set(LlamaModelLoadingMode.mmapOnly.rawValue, forKey: SpeedSettings.modelLoadingModeKey)

        XCTAssertEqual(LlamaModelLoadingMode.preferred(from: defaults), .mmapOnly)
    }

    func testUnknownSavedChoiceFallsBackToMmapAndMlock() {
        let defaults = makeDefaults()
        defaults.set("unknown", forKey: SpeedSettings.modelLoadingModeKey)

        XCTAssertEqual(LlamaModelLoadingMode.preferred(from: defaults), .mmapAndMlock)
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "ghostype.model-loading-mode-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }
}
