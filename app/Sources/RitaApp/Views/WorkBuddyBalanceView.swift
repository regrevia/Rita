import SwiftUI
import WebKit

/// Only an explicit, unambiguous remaining balance may cross the website boundary.
struct WorkBuddyBalanceView: NSViewRepresentable {
    let url: URL
    let found: (Double) -> Void

    static func balance(_ text: String) -> Double? {
        let matches = text.matches(of: #/(?:剩余积分|可用积分|积分余额|积分剩余|Remaining credits|Available credits)\s*[:：]?\s*([0-9]+(?:,[0-9]{3})*(?:\.[0-9]+)?)(?![0-9.,%％])/#)
        guard matches.count == 1, let first = matches.first,
              let value = Double(first.1.replacingOccurrences(of: ",", with: "")), value.isFinite else { return nil }
        return value
    }

    final class Coordinator {
        var monitor: Task<Void, Never>?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.load(URLRequest(url: url))
        context.coordinator.monitor = Task { @MainActor [weak web] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let web else { return }
                guard !web.isLoading, let page = web.url, page.scheme == "https",
                      ["www.workbuddy.cn", "workbuddy.cn"].contains(page.host),
                      page.path == "/profile/plans-usage",
                      let labels = try? await web.evaluateJavaScript(#"""
                      location.pathname.replace(/\/$/, "") === "/profile/plans-usage"
                        ? (document.body.innerText.match(/(?:剩余积分|可用积分|积分余额|积分剩余|Remaining credits|Available credits)\s*[:：]?\s*[0-9][0-9,.%％]*/g) || []).join("\n") : ""
                      """#, in: nil, contentWorld: .defaultClient) as? String,
                      !Task.isCancelled, web.url == page, let amount = Self.balance(labels) else { continue }
                found(amount)
                return
            }
        }
        return web
    }
    func updateNSView(_ web: WKWebView, context: Context) {}
    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.monitor?.cancel()
        web.stopLoading()
    }
}
