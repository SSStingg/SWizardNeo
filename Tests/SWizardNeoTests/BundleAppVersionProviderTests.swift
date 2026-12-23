import XCTest
@testable import SWizardNeo

final class BundleAppVersionProviderTests: XCTestCase {

    func testDisplayVersionUsesShortAndBuildWhenBothAvailable() {
        let provider = BundleAppVersionProvider {
            [
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "45"
            ]
        }

        XCTAssertEqual(provider.displayVersion, "1.2.3 (45)")
    }

    func testDisplayVersionUsesShortWhenBuildMissing() {
        let provider = BundleAppVersionProvider {
            ["CFBundleShortVersionString": "1.2.3"]
        }

        XCTAssertEqual(provider.displayVersion, "1.2.3")
    }

    func testDisplayVersionUsesBuildWhenShortMissing() {
        let provider = BundleAppVersionProvider {
            ["CFBundleVersion": "9001"]
        }

        XCTAssertEqual(provider.displayVersion, "9001")
    }

    func testDisplayVersionFallsBackToUnifiedCurrentWhenMissing() {
        let provider = BundleAppVersionProvider { nil }

        XCTAssertEqual(provider.displayVersion, "1.0.3")
        XCTAssertEqual(provider.displayVersion, AppVersionInfo.current)
    }

    func testDisplayVersionAvoidsDuplicateShortAndBuildValues() {
        let provider = BundleAppVersionProvider {
            [
                "CFBundleShortVersionString": "1.0.0",
                "CFBundleVersion": "1.0.0"
            ]
        }

        XCTAssertEqual(provider.displayVersion, "1.0.0")
    }

    func testDefaultProviderUsesBundleVersion() {
        let provider = DefaultAppVersionProvider(
            bundleProvider: StaticVersionProvider(displayVersion: "1.0.0")
        )

        XCTAssertEqual(provider.displayVersion, "1.0.0")
    }
}

private struct StaticVersionProvider: AppVersionProviding {
    let displayVersion: String
}
