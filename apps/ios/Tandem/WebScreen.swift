import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Shows Tandem's interface from files inside the app. The page talks straight
/// to your computers; this shell only adds what a web page cannot do.
struct WebScreen: UIViewRepresentable {
    static let home = URL(string: "tandem://app/index.html")!

    func makeCoordinator() -> Bridge { Bridge() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(AppFiles(), forURLScheme: "tandem")
        configuration.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "tandem")
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let web = PlainWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = context.coordinator
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.isOpaque = false
        web.backgroundColor = .clear
        #if DEBUG
        web.isInspectable = true
        #endif
        web.load(URLRequest(url: Self.home))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    final class Bridge: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
        @MainActor
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
            // Only our own page may use the shell.
            guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.protocol == "tandem",
                  let body = message.body as? [String: Any] else { return (nil, "refused") }
            switch body["do"] as? String {
            case "scan": return (await Scanner.scan(over: message.webView?.window?.rootViewController), nil)
            case "awake":
                UIApplication.shared.isIdleTimerDisabled = body["on"] as? Bool ?? false
                return (nil, nil)
            case "tap":
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                return (nil, nil)
            case "copy":
                UIPasteboard.general.string = body["text"] as? String
                return (nil, nil)
            default: return (nil, "unknown")
            }
        }

        /// The app never becomes a browser: anything else opens in Safari.
        func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if url.scheme == "tandem" { return .allow }
            if action.navigationType == .linkActivated, url.scheme == "https" { await UIApplication.shared.open(url) }
            return .cancel
        }

        /// iOS may reclaim the page's memory in the background; bring it straight back.
        func webViewWebContentProcessDidTerminate(_ web: WKWebView) { web.load(URLRequest(url: WebScreen.home)) }
    }
}

/// Tandem draws its own row of keys, so the arrows iOS adds above the keyboard would only take space.
final class PlainWebView: WKWebView {
    override var inputAccessoryView: UIView? { nil }
}

/// Serves the bundled interface, and nothing else.
final class AppFiles: NSObject, WKURLSchemeHandler {
    private let root = Bundle.main.url(forResource: "web", withExtension: nil)!.standardizedFileURL

    func webView(_ web: WKWebView, start task: WKURLSchemeTask) {
        let url = task.request.url!
        let path = url.path == "/" ? "index.html" : String(url.path.dropFirst())
        let file = root.appending(path: path).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/"), let data = try? Data(contentsOf: file) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let type = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let policy = "default-src 'self'; connect-src http://*:48800 ws://*:48800; img-src 'self' data: blob:; media-src blob:; style-src 'self' 'unsafe-inline'; base-uri 'none'"
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
            "Content-Type": type, "Content-Length": String(data.count), "Content-Security-Policy": policy,
        ])!)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ web: WKWebView, stop task: WKURLSchemeTask) {}
}
