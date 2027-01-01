import XCTest
@testable import RitaRuntime

final class DiscussionCapacityHardwareTests: XCTestCase {
    func testInitialCeilingMatchesHardwareProfile() {
        let cases: [(physical: Int, logical: Int, lowPower: Bool, expected: Int)] = [
            (1, 1, false, 1),
            (2, 4, false, 1),
            (4, 4, false, 2),
            (4, 8, false, 3),
            (6, 12, false, 4),
            (8, 16, false, 4),
            (8, 2, false, 1),
            (4, 8, true, 2),
            (6, 12, true, 2),
            (2, 4, true, 1)
        ]
        for testCase in cases {
            let profile = DiscussionHardwareProfile(
                physicalCores: testCase.physical,
                logicalCores: testCase.logical,
                isLowPowerMode: testCase.lowPower
            )
            XCTAssertEqual(
                profile.initialCeiling,
                testCase.expected,
                "physical \(testCase.physical), logical \(testCase.logical), lowPower \(testCase.lowPower)"
            )
        }
    }

    func testInvalidProfileValuesFallBackToSafeCeilings() {
        XCTAssertEqual(DiscussionHardwareProfile(physicalCores: 0, logicalCores: 0, isLowPowerMode: false).initialCeiling, 1)
        XCTAssertEqual(DiscussionHardwareProfile(physicalCores: 4, logicalCores: 0, isLowPowerMode: false).initialCeiling, 2)
        XCTAssertEqual(DiscussionHardwareProfile(physicalCores: 0, logicalCores: 8, isLowPowerMode: false).initialCeiling, 1)
    }

    func testDiscoveredProfileHasPositiveValuesAndBoundedCeiling() {
        let profile = DiscussionHardwareProfile.current()
        XCTAssertGreaterThanOrEqual(profile.physicalCores, 1)
        XCTAssertGreaterThanOrEqual(profile.logicalCores, 1)
        XCTAssertTrue((1...4).contains(profile.initialCeiling))
    }

    func testLowPowerModeLowersActorCeiling() async {
        let standard = DiscussionCapacity(profile: .init(physicalCores: 4, logicalCores: 8, isLowPowerMode: false))
        let lowPower = DiscussionCapacity(profile: .init(physicalCores: 4, logicalCores: 8, isLowPowerMode: true))
        let standardLimit = await standard.limit(for: .codex)
        let lowPowerLimit = await lowPower.limit(for: .codex)
        XCTAssertEqual(standardLimit, 3)
        XCTAssertEqual(lowPowerLimit, 2)
    }

    func testProcessorInitializerUsesPhysicalCorePolicy() async {
        let twelve = DiscussionCapacity(processors: 12)
        let four = DiscussionCapacity(processors: 4)
        let single = DiscussionCapacity(processors: 1)
        let twelveLimit = await twelve.limit(for: .codex)
        let fourLimit = await four.limit(for: .codex)
        let singleLimit = await single.limit(for: .codex)
        XCTAssertEqual(twelveLimit, 4)
        XCTAssertEqual(fourLimit, 2)
        XCTAssertEqual(singleLimit, 1)
    }
}
