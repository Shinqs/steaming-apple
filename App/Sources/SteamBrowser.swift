import AppKit
import Carbon
import SwiftUI
import WebKit

extension Notification.Name {
    static let toggleSteamBrowser = Notification.Name("SteamingApple.toggleSteamBrowser")
}

enum SteamBrowserShortcut {
    static let label = "⇧ + Tab"

    static func matches(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.shift, .command, .control, .option])
        return event.keyCode == UInt16(kVK_Tab) && modifiers == .shift
    }
}

@MainActor
struct SteamBrowser: View {
    let close: () -> Void
    @State private var address = ""
    @State private var message: String?
    @State private var browser = BrowserSession()
    @FocusState private var editingAddress: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button("Zurück", systemImage: "chevron.left") { browser.view.goBack() }
                     .labelStyle(.iconOnly)
                Button("Neu laden", systemImage: "arrow.clockwise") { browser.view.reload() }
                     .labelStyle(.iconOnly)
                TextField("Adresse oder Suchbegriff", text: $address)
                    .textFieldStyle(.roundedBorder)
                    .focused($editingAddress)
                    .onSubmit(navigate)
                Button("Schließen", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            if let message { Text(message).font(.caption).padding(8) }
            BrowserSurface(view: browser.view)
        }
        .frame(minWidth: 620, minHeight: 450)
        .onAppear { editingAddress = true }
        .onDisappear { browser.view.stopLoading() }
    }

    private func navigate() {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if !value.contains(where: \.isWhitespace), value.contains(".") || value.contains(":") {
            let candidate = URL(string: value.contains("://") ? value : "https://\(value)")
            if let candidate, browser.allows(candidate) {
                message = nil
                browser.view.load(URLRequest(url: candidate))
            } else {
                message = "Gib eine gültige Webadresse ein."
            }
        } else {
            var search = URLComponents(string: "https://duckduckgo.com/")!
            search.queryItems = [URLQueryItem(name: "q", value: value)]
            guard let url = search.url else { return }
            message = nil
            browser.view.load(URLRequest(url: url))
        }
    }
}

private struct BrowserSurface: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

@MainActor
private final class BrowserSession: NSObject, WKNavigationDelegate, WKUIDelegate {
    let view: WKWebView

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = self
    }

    func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return false }
        return scheme == "http" || scheme == "https"
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.request.url.map(allows) == true ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, allows(url) { webView.load(navigationAction.request) }
        return nil
    }
}
