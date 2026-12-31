import Network
import SwiftUI
import WebKit

/// Answers a page's own address, and only that: its HTML, and the data the owner allowed it.
@MainActor
final class PageServer: NSObject, WKURLSchemeHandler {
    let id: String
    private let html: String
    /// Asked anew each time, so that what the owner takes back is gone at once.
    private let data: @MainActor (String) async -> BrainJSON?
    /// WebKit doesn't take an answer to a question it dropped: that is an exception.
    private var open: Set<ObjectIdentifier> = []

    init(id: String, html: String, data: @escaping @MainActor (String) async -> BrainJSON?) {
        (self.id, self.html, self.data) = (id, html, data)
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let key = ObjectIdentifier(task)
        open.insert(key)
        switch PageLock.request(task.request.url, method: task.request.httpMethod, of: id) {
        case .page: finish(task, key, PageLock.document(html, id: id), type: "text/html")
        case .nothing: refuse(task, key)
        case .data(let name):
            Task {
                guard let json = await data(name), let body = try? JSONEncoder().encode(json) else { return refuse(task, key) }
                finish(task, key, body, type: "application/json")
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { open.remove(ObjectIdentifier(task)) }

    private func finish(_ task: any WKURLSchemeTask, _ key: ObjectIdentifier, _ body: Data, type: String) {
        guard open.contains(key), let url = task.request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: PageLock.headers(id, type: type, length: body.count))
        else { return refuse(task, key) }
        open.remove(key)
        task.didReceive(response)
        task.didReceive(body)
        task.didFinish()
    }

    private func refuse(_ task: any WKURLSchemeTask, _ key: ObjectIdentifier) {
        guard open.remove(key) != nil else { return }
        task.didFailWithError(URLError(.noPermissionsToReadFile))
    }
}

/// A web view with every way out closed. Without one of its locks it isn't made.
@MainActor
enum LockedWebView {
    /// Nothing listens there. Every connection of a page would go through it, so none arrives, and the
    /// name of a server isn't looked up either.
    static func deadEnd() -> ProxyConfiguration {
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 9))
        proxy.allowFailover = false
        return proxy
    }

    static func rules() async throws -> WKContentRuleList {
        guard let rules = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "tako-page", encodedContentRuleList: PageLock.rules) else {
            throw PageProblem("Sandtrout couldn't lock the page off from the internet on this Mac, so it doesn't show it. Try again, or restart Sandtrout.")
        }
        return rules
    }

    static func make(_ server: PageServer, rules: WKContentRuleList) throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [deadEnd()]
        configuration.websiteDataStore = store
        configuration.setURLSchemeHandler(server, forURLScheme: PageLock.scheme)
        configuration.userContentController.add(rules)
        configuration.userContentController.addUserScript(WKUserScript(source: PageLock.script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.suppressesIncrementalRendering = false
        // Calls between browsers go past policy, rules and proxy. Their switch has no public name.
        guard turnOff("PeerConnection", in: configuration.preferences) else {
            throw PageProblem("Sandtrout can't close every way out of a page on this version of macOS, so it doesn't show it. A newer Sandtrout may be able to.")
        }
        _ = turnOff("MediaDevices", in: configuration.preferences)
        // Off by itself, and gone from later systems.
        _ = turnOff("DNSPrefetching", in: configuration.preferences)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.allowsLinkPreview = false
        view.allowsBackForwardNavigationGestures = false
        view.underPageBackgroundColor = Ink.floor
        return view
    }

    /// A private setting, found by its setter: without that, writing it would end Sandtrout.
    static func turnOff(_ name: String, in preferences: WKPreferences) -> Bool {
        guard preferences.responds(to: NSSelectorFromString("_set\(name)Enabled:")) else { return false }
        preferences.setValue(false, forKey: name + "Enabled")
        return true
    }
}

/// One page, locked. A new version or an answer to "reload" makes a new one.
struct PageWebView: NSViewRepresentable {
    let id: String
    let html: String
    let rules: WKContentRuleList
    let data: @MainActor (String) async -> BrainJSON?
    let failed: @MainActor (String) -> Void

    func makeCoordinator() -> Guard { Guard(id: id, failed: failed) }

    func makeNSView(context: Context) -> NSView {
        do {
            let view = try LockedWebView.make(PageServer(id: id, html: html, data: data), rules: rules)
            view.navigationDelegate = context.coordinator
            view.uiDelegate = context.coordinator
            if let address = PageLock.address(id) { view.load(URLRequest(url: address)) }
            return view
        } catch {
            let (why, failed) = (error.localizedDescription, failed)
            // Not while SwiftUI builds its views.
            Task { failed(why) }
            return NSView()
        }
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: Guard) { (view as? WKWebView)?.stopLoading() }

    /// Lets nothing lead away from the page: no link, form, window, download, camera or file.
    @MainActor
    final class Guard: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let id: String
        private let failed: @MainActor (String) -> Void

        init(id: String, failed: @escaping @MainActor (String) -> Void) { (self.id, self.failed) = (id, failed) }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            !action.shouldPerformDownload && PageLock.mayOpen(action.request.url, isWholePage: action.targetFrame?.isMainFrame == true, id: id) ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            response.canShowMIMEType && PageLock.mayOpen(response.response.url, isWholePage: response.isForMainFrame, id: id) ? .allow : .cancel
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            failed("The page was closed because it broke or used too much memory. Reload it to try again.")
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

        func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
                     type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }
    }
}
