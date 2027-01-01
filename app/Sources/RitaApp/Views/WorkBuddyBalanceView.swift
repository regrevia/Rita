import SwiftUI
import WebKit

/// Only an explicit, unambiguous remaining balance may cross the website boundary.
struct WorkBuddyBalanceView: NSViewRepresentable {
    let url: URL
    // Dedicated WebKit profile, separate from the inspector and other websites.
    static let profile = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "5A51B115-E2E2-48A3-A4E3-5A26DA092E72")!)
    static func clearSession() async {
        await profile.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    var silent = false
    let found: (Double) -> Void

    static func balance(_ text: String) -> Double? {
        let matches = text.matches(of: #/(?:剩余积分|可用积分|积分余额|积分剩余|Remaining credits|Available credits)\s*[:：]?\s*([0-9]+(?:,[0-9]{3})*(?:\.[0-9]+)?)(?![0-9.,%％])/#)
        guard matches.count == 1, let first = matches.first,
              let value = Double(first.1.replacingOccurrences(of: ",", with: "")), value.isFinite else { return nil }
        return value
    }

    static let extract = #"""
    (() => {
      if (!["https://www.workbuddy.cn", "https://workbuddy.cn"].includes(location.origin) ||
          !/^\/profile\/(plans-usage|credits-usage)\/?$/.test(location.pathname)) return "";
      const values = [...document.querySelectorAll(".buddy-one-credits__total, .credits-usage__totals-value")]
        .filter(el => el.getClientRects().length);
      if (values.length) {
        if (values.length !== 1) return "";
        const value = values[0].innerText.trim();
        return /^[\d,.]+(?:\s*\/\s*[\d,.]+)?$/.test(value) ? "可用积分 " + value : "";
      }
      return (document.body.innerText.match(/(?:剩余积分|可用积分|积分余额|积分剩余|Remaining credits|Available credits)\s*[:：]?\s*[0-9][0-9,.%％]*/g) || []).join("\n");
    })()
    """#

    @MainActor final class Coordinator: NSObject, WKUIDelegate {
        var monitor: Task<Void, Never>?
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil, navigationAction.request.url?.scheme == "https" {
                webView.load(navigationAction.request)
            }
            return nil
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = Self.profile
        let web = WKWebView(frame: .zero, configuration: config)
        if !silent { web.uiDelegate = context.coordinator }
        web.load(URLRequest(url: url))
        context.coordinator.monitor = Task { @MainActor [weak web] in
            let deadline = ContinuousClock.now + .seconds(15)
            while !Task.isCancelled && (!silent || ContinuousClock.now < deadline) {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let web else { return }
                guard !web.isLoading, let page = web.url, page.scheme == "https",
                      ["www.workbuddy.cn", "workbuddy.cn"].contains(page.host),
                      let labels = try? await web.evaluateJavaScript(Self.extract, in: nil, contentWorld: .defaultClient) as? String,
                      !Task.isCancelled, web.url == page, let amount = Self.balance(labels) else { continue }
                found(amount)
                return
            }
            if silent { web?.stopLoading() }
        }
        return web
    }
    func updateNSView(_ web: WKWebView, context: Context) {}
    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.monitor?.cancel()
        web.stopLoading()
    }
}
