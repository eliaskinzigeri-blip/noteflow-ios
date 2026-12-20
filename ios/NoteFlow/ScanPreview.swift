#if SCAN_PREVIEW
import SwiftUI
import WebKit

/// Uniquement dans l’IPA de test. L'authentification Vercel est isolée du
/// scanner, du trousseau et de la session habituelle de NoteFlow.
struct ScanPreview: View {
    @Environment(\.dismiss) private var dismiss
    @State private var authorized = false
    @State private var error = ""
    var body: some View {
        NavigationStack {
            VStack {
                if !error.isEmpty {
                    Text(error).font(.footnote)
                    Button("Recommencer") { authorized = false; error = "" }
                } else {
                    PreviewBrowser(scanner: authorized, ready: { authorized = true },
                                   failed: { error = $0 }).id(authorized)
                }
            }
            .navigationTitle(authorized ? "NoteFlow · test" : "Accès Vercel · test")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Fermer") { dismiss() } }
        }
    }
}

private struct PreviewBrowser: UIViewRepresentable {
    static let host = "noteflow-git-codex-vision-lecture-local-07099c-eliass-projects1.vercel.app"
    static let store = WKWebsiteDataStore.nonPersistent()
    let scanner: Bool
    let ready: () -> Void
    let failed: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = Self.store
        if scanner {
            config.limitsNavigationsToAppBoundDomains = true
            let bridge = config.userContentController
            bridge.add(context.coordinator, name: "noteflow")
            bridge.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "nfscan")
            bridge.addUserScript(WKUserScript(source: "window.nfScanner = true;", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: URL(string:"https://\(Self.host)/#/scan")!))
        return view
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
        private let parent: PreviewBrowser
        private let scanner = DocScanner.Bridge()
        init(_ parent: PreviewBrowser) { self.parent = parent }

        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            if !parent.scanner, view.url?.host == PreviewBrowser.host, view.url?.scheme == "https",
               view.url?.path == "/" || view.url?.path == "" { parent.ready() }
        }

        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            parent.failed(error.localizedDescription)
        }

        func webViewWebContentProcessDidTerminate(_ view: WKWebView) { view.reload() }

        func webView(_ view: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if !parent.scanner && action.targetFrame == nil { view.load(action.request) }
            return nil
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            // Le site vérifie la présence de « noteflow ». Aucun accès aux autres fonctions natives.
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            guard parent.scanner, message.frameInfo.isMainFrame,
                  message.frameInfo.securityOrigin.host == PreviewBrowser.host,
                  message.frameInfo.securityOrigin.protocol == "https" else {
                replyHandler(nil, "Origine non autorisée")
                return
            }
            scanner.userContentController(controller, didReceive: message, replyHandler: replyHandler)
        }
    }
}
#endif
