import WebKit
import XCTest
@testable import RitaApp

final class WorkBuddyBalanceTests: XCTestCase {
    @MainActor func testOfficialCreditLayoutsAndIsolatedProfile() async throws {
        XCTAssertTrue(WorkBuddyBalanceView.profile.isPersistent)
        XCTAssertNotEqual(WorkBuddyBalanceView.profile.identifier, WKWebsiteDataStore.default().identifier)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 700, height: 530), configuration: config)
        for (path, html, expected) in [
            ("plans-usage", "可用积分<div class='buddy-one-credits__total'>1,234.5<span> / 2,000</span></div>剩余积分 10", 1234.5),
            ("credits-usage", "<span class='credits-usage__totals-value'>0</span>可用积分", 0),
            ("plans-usage", "<div class='buddy-one-credits__total'>50%</div>剩余积分 10", nil),
            ("login", "剩余积分 999", nil)
        ] {
            web.loadHTMLString("<meta charset='utf-8'>" + html, baseURL: URL(string: "https://www.workbuddy.cn/profile/" + path))
            let deadline = ContinuousClock.now + .seconds(5)
            while web.isLoading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            let labels = try await web.evaluateJavaScript(WorkBuddyBalanceView.extract, in: nil, contentWorld: .defaultClient)
            XCTAssertEqual(WorkBuddyBalanceView.balance(try XCTUnwrap(labels as? String)), expected, path)
        }
    }

    @MainActor func testOnlyExplicitRemainingBalance() async {
        XCTAssertEqual(WorkBuddyBalanceView.balance("剩余积分：\n1,234.5"), 1234.5)
        XCTAssertEqual(WorkBuddyBalanceView.balance("可用积分 0"), 0)
        for text in ["剩余积分 50%", "消耗积分 31", "积分余额 -2", "剩余积分 1,23", "剩余积分 12 可用积分 10"] {
            XCTAssertNil(WorkBuddyBalanceView.balance(text))
        }
    }
}
