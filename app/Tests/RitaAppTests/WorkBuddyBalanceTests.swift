import XCTest
@testable import RitaApp

final class WorkBuddyBalanceTests: XCTestCase {
    @MainActor func testOnlyExplicitRemainingBalance() async {
        XCTAssertEqual(WorkBuddyBalanceView.balance("剩余积分：\n1,234.5"), 1234.5)
        XCTAssertEqual(WorkBuddyBalanceView.balance("可用积分 0"), 0)
        for text in ["剩余积分 50%", "消耗积分 31", "积分余额 -2", "剩余积分 1,23", "剩余积分 12 可用积分 10"] {
            XCTAssertNil(WorkBuddyBalanceView.balance(text))
        }
    }
}
