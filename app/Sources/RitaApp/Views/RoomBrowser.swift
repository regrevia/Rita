import SwiftUI
import WebKit
import CryptoKit

struct RoomBrowserView: NSViewRepresentable {
    let controller: RoomBrowser
    let thread: String?
    func makeNSView(context: Context) -> WKWebView { controller.page(thread) }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

@MainActor @Observable
final class RoomBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
    private(set) var address = "http://localhost:3000"
    private(set) var room = ""
    var allowed = false {
        didSet { if !allowed { generation += 1 } }
    }
    private var generation = 0
    private var busy = false
    private(set) var webView: WKWebView?
    var visible: Bool { webView?.window != nil && webView?.isHiddenOrHasHiddenAncestor == false }

    // Thread IDs are primary keys across all projects.
    static func profile(_ id: String) -> UUID {
        let bytes = SHA256.hash(data: Data(("rita.room." + id).utf8))
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    func releasePage() {
        allowed = false
        webView?.stopLoading()
        webView = nil
        room = ""
        address = "http://localhost:3000"
    }

    func page(_ thread: String?) -> WKWebView {
        let key = thread.map { Self.profile($0).uuidString } ?? ""
        if let webView, room == key { return webView }
        if webView != nil { releasePage() }
        room = key
        let config = WKWebViewConfiguration()
        config.websiteDataStore = thread.map { WKWebsiteDataStore(forIdentifier: Self.profile($0)) } ?? .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.allowsBackForwardNavigationGestures = true
        view.navigationDelegate = self
        view.uiDelegate = self
        webView = view
        open(address)
        return view
    }

    @discardableResult
    func open(_ input: String) -> Bool {
        guard let url = URL(string: input), ["https", "http"].contains(url.scheme?.lowercased()),
              url.host != nil, url.user == nil, url.password == nil else { return false }
        address = url.absoluteString
        webView?.load(URLRequest(url: url))
        return true
    }

    func webView(_ view: WKWebView, didCommit navigation: WKNavigation!) {
        guard view === webView, let url = view.url else { return }
        generation += 1
        address = url.absoluteString
    }

    func webView(_ view: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, let url = action.request.url { open(url.absoluteString) }
        return nil
    }

    func perform(_ args: [String]) async -> String? {
        guard args.count >= 2, !room.isEmpty, args[0] == room, visible, allowed, !busy,
              let view = webView else { return nil }
        let op = args[1]
        if op == "open", args.count == 3 {
            guard !view.isLoading, args[2].hasPrefix("https://") else { return nil }
            return open(args[2]) ? "loading" : nil
        }
        guard !view.isLoading, ["view","click","fill","scroll"].contains(op),
              args.count == (op == "view" ? 2 : op == "fill" ? 4 : 3) else { return nil }
        busy = true
        defer { busy = false }
        let stamp = generation
        let result = try? await view.callAsyncJavaScript(Self.command,
            arguments: ["epoch": stamp, "op": op, "ref": args.dropFirst(2).first ?? "", "text": args.last ?? ""],
            in: nil, contentWorld: .defaultClient)
        guard view === webView, allowed, visible, stamp == generation else { return nil }
        return result as? String
    }

    // Node references are valid only for the last snapshot of this document.
    private static let command = """
    const shown = el => el && el.isConnected && el.getClientRects().length && !el.disabled;
    const label = el => (el.getAttribute('aria-label') || el.innerText || el.placeholder || '').trim().slice(0,80);
    if(op==='view'){
      const controls = [...document.querySelectorAll('a,button,input[type=search],input[type=text],input:not([type]),[role=button]')]
        .filter(shown).slice(0,80);
      const refs = globalThis.ritaRefs = new Map();
      const lines = controls.map(el=>{
        const n = globalThis.ritaNext = (globalThis.ritaNext || 0)+1;
        const id = epoch+'-'+n; refs.set(id,[el,label(el),el.href]);
        return id+' '+el.tagName+' '+label(el);
      });
      return [location.origin,document.title.slice(0,120),...lines,document.body.innerText.slice(0,3500)].join('\\n');
    }
    if(op==='scroll'){ scrollBy(0,Math.max(-1600,Math.min(1600,Number(ref)||0))); return 'ok'; }
    if(!ref.startsWith(epoch+'-'))return null;
    const [el,name,href] = globalThis.ritaRefs?.get(ref) || [];
    if(!shown(el)||name!==label(el)||href!==el.href) return null;
    if(op==='fill'){
      if(!['text','search'].includes(el.type)||el.readOnly||el.autocomplete.match(/password|cc-|one-time-code/i))return null;
      el.focus(); el.value=text; el.dispatchEvent(new Event('input',{bubbles:true}));
    }else{
      if(href && !/^https?:/.test(href))return null;
      el.click();
    }
    globalThis.ritaRefs.clear();
    return 'ok';
    """
    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reload() { webView?.reload() }

    func captureSnapshot(into store: AppStore) async {
        guard let webView else { return }
        do {
            let image = try await webView.takeSnapshot(configuration: nil)
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else { return }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("rita-page-\(UUID().uuidString.prefix(8)).png")
            try png.write(to: url, options: .atomic)
            store.attachFile(path: url.path)
        } catch {
            store.lastErrorMessage = error.localizedDescription
        }
    }

    func extractText(into store: AppStore) async {
        guard let webView else { return }
        let js = """
        JSON.stringify({
          title: document.title || '',
          url: location.href || '',
          text: (document.body ? document.body.innerText : '').trim().slice(0, 5000)
        })
        """
        do {
            let raw = try await webView.evaluateJavaScript(js) as? String ?? ""
            guard let data = raw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return }
            let title = obj["title"] ?? ""
            let url = obj["url"] ?? ""
            let text = obj["text"] ?? ""
            let block = L10n.pick(
                "网页「\(title)」(\(url)) 内容摘要：\n\(text)\n\n",
                "Page \"\(title)\" (\(url)):\n\(text)\n\n"
            )
            store.appendToComposer(block)
        } catch {
            store.lastErrorMessage = error.localizedDescription
        }
    }
}
