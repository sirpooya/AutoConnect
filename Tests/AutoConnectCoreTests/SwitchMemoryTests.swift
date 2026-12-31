import XCTest
@testable import AutoConnectCore

final class SwitchMemoryTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        suiteName = "autoconnect.tests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// A first launch must never dial a VPN nobody has switched on.
    func testStartsOff() {
        XCTAssertFalse(SwitchMemory.wasOn(defaults: defaults))
    }

    func testRemembersTheLastPosition() {
        SwitchMemory.record(isOn: true, defaults: defaults)
        XCTAssertTrue(SwitchMemory.wasOn(defaults: defaults))

        SwitchMemory.record(isOn: false, defaults: defaults)
        XCTAssertFalse(SwitchMemory.wasOn(defaults: defaults))
    }

    func testResumesOnlyWhatWasLeftOn() {
        func resumes(
            wasOn: Bool = true, isIdle: Bool = true,
            isConfigured: Bool = true, needsApproval: Bool = false
        ) -> Bool {
            SwitchMemory.shouldResume(
                wasOn: wasOn, isIdle: isIdle,
                isConfigured: isConfigured, needsApproval: needsApproval
            )
        }

        XCTAssertTrue(resumes())
        XCTAssertFalse(resumes(wasOn: false))
        // An adopted tunnel, or a click that beat the launch to it.
        XCTAssertFalse(resumes(isIdle: false))
        XCTAssertFalse(resumes(isConfigured: false))
        XCTAssertFalse(resumes(needsApproval: true))
    }
}
