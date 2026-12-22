import Photos
import SwiftUI
import UIKit
import WebKit

/// Le site NoteFlow en plein écran. Il envoie le planning à l'app par `window.webkit.messageHandlers.noteflow`.
struct WebView: UIViewRepresentable {
    let url: URL

    /// Lu par l'app dans la page, sans rien changer au site : la clé du mode focus du compte connecté. Elle sert aux
    /// notifications de l'école (Inbox.swift) et à lier les tweaks YouTube et Twitch. Le jeton de session reste dans la page.
    private static let keyScript = """
    (function () {
      var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.noteflow;
      if (!bridge) return;
      var sent = '', charge = '', tries = 0;
      async function run() {
        try {
          var token = null;
          for (var i = 0; i < localStorage.length; i++) {
            var k = localStorage.key(i);
            if (/^sb-.*-auth-token$/.test(k)) {
              var v = JSON.parse(localStorage.getItem(k) || 'null');
              token = (v && (v.access_token || (v.currentSession && v.currentSession.access_token))) || token;
            }
          }
          if (!token) return;
          var res = await fetch('/api/v2/routine/focus', { headers: { Authorization: 'Bearer ' + token } });
          if (!res.ok) return;
          var f = await res.json();
          if (f && f.key && f.key !== sent) {
            sent = f.key;
            bridge.postMessage(JSON.stringify({ type: 'focus', key: f.key }));
          }
          // Recharge intelligente : l'app envoie elle-même le pourcentage de la batterie (Battery.swift)
          if (!charge) {
            var c = await fetch('/api/v2/routine/charge', { headers: { Authorization: 'Bearer ' + token } });
            var cj = c.ok ? await c.json() : null;
            if (cj && cj.on && cj.key) { charge = cj.key; bridge.postMessage(JSON.stringify({ type: 'charge', key: cj.key })); }
          }
        } catch (e) { /* hors ligne ou pas encore connecté : nouvel essai plus tard */ }
      }
      // Session pas encore prête ou jeton en cours de renouvellement : quelques essais, puis à chaque retour dans l'app
      var timer = setInterval(function () { if (sent || ++tries > 20) clearInterval(timer); else run(); }, 5000);
      document.addEventListener('visibilitychange', function () { if (!document.hidden) run(); });
    })();
    """

    /// La page reste ouverte des jours dans l'app : au retour dans l'app, si le site a été mis à jour entre-temps
    /// (empreintes de ses fichiers principaux changées), elle se recharge pour afficher la nouvelle version.
    private static let freshScript = """
    (function () {
      var files = ['/index.html', '/app.js', '/focus.js', '/v2.js', '/routine.js', '/styles.css', '/sw.js'];
      var base = null, busy = false;
      async function signature() {
        var tags = await Promise.all(files.map(function (f) {
          return fetch(f, { method: 'HEAD', cache: 'no-store' }).then(function (r) { return r.ok ? (r.headers.get('etag') || '') : '?'; });
        }));
        return tags.indexOf('?') >= 0 ? null : tags.join('|');
      }
      signature().then(function (s) { base = s; }).catch(function () {});
      document.addEventListener('visibilitychange', async function () {
        if (document.hidden || busy) return;
        busy = true;
        try {
          var now = await signature();
          // Pas pendant un scan de documents : la page perdrait les pages en cours
          if (now && base && now !== base && !localStorage.getItem('nf-scan-ctx') && !sessionStorage.getItem('nf-scan-ctx')) location.reload();
          else if (now && !base) base = now;
        } catch (e) { /* hors ligne : on garde la page */ }
        busy = false;
      });
    })();
    """

    private static weak var current: WKWebView?
    private static var pending: String?

    /// Ouvre une page de NoteFlow (« #/notes ») depuis une notification ; un lien complet part dans Safari.
    /// Focus changé depuis l'app (panneau du Centre de contrôle) : le site relit son focus (bandeau et minuteur)
    static func focusChanged() {
        current?.evaluateJavaScript("window.dispatchEvent(new Event('nf-focus-changed'))")
    }

    static func open(_ target: String) {
        if target.hasPrefix("https://") {
            if let link = URL(string: target) { UIApplication.shared.open(link) }
            return
        }
        guard target.hasPrefix("#") else { return }
        guard let view = current, !view.isLoading else { pending = target; return }
        go(view, target)
    }

    private static func go(_ view: WKWebView, _ target: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [target]), let list = String(data: data, encoding: .utf8) else { return }
        view.evaluateJavaScript("location.hash = \(list)[0]")
    }

    func makeCoordinator() -> Coordinator { Coordinator(home: url) }

    /// Scripts de la page ; refaits quand la copie de la session change, pour qu'un rechargement remette la dernière.
    static func scripts(_ controller: WKUserContentController) {
        controller.removeAllUserScripts()
        // Prévient le site que cette version de l'app sait scanner des documents (les boutons photo ouvrent alors le scanner)
        controller.addUserScript(WKUserScript(source: "window.nfScanner = true; window.nfReader = true; window.nfCalib = true; window.nfTurn = true;", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // Version de l'app, pour que le site dise quand une mise à jour manque (lecture du scan sur l'iPhone…)
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "").filter { $0.isNumber || $0 == "." }
        controller.addUserScript(WKUserScript(source: "window.nfAppVersion = \"\(version)\";", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if let restore = Session.restoreScript() {
            controller.addUserScript(WKUserScript(source: restore, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        controller.addUserScript(WKUserScript(source: Session.watchScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: keyScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: freshScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        // Domaine lié à l'app (WKAppBoundDomains) : le service worker du site tourne aussi dans l'app,
        // donc les pages et les parcours déjà chargés marchent hors ligne
        config.limitsNavigationsToAppBoundDomains = true
        config.userContentController.add(context.coordinator, name: "noteflow")
        config.userContentController.addScriptMessageHandler(DocScanner.Bridge(), contentWorld: .page, name: "nfscan")
        WebView.scripts(config.userContentController)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.isOpaque = false
        view.backgroundColor = UIColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1)
        if #available(iOS 16.4, *) { view.isInspectable = true }
        // Après un redémarrage, iOS relance l'app en arrière-plan (localisation) avant le premier déverrouillage :
        // le stockage du site est alors illisible et la page s'ouvrirait déconnectée. On attend le déverrouillage.
        if UIApplication.shared.isProtectedDataAvailable {
            view.load(URLRequest(url: url))
        } else {
            context.coordinator.loadAfterUnlock(view)
        }
        WebView.current = view
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        let home: URL
        private var waiting: [NSObjectProtocol] = []

        init(home: URL) { self.home = home }

        /// Charge la page au déverrouillage (ou au retour dans l'app, si iOS l'avait suspendue entre-temps)
        func loadAfterUnlock(_ view: WKWebView) {
            let names = [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification]
            waiting = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self, weak view] _ in
                    guard let self, let view, !self.waiting.isEmpty, UIApplication.shared.isProtectedDataAvailable else { return }
                    self.waiting.forEach { NotificationCenter.default.removeObserver($0) }
                    self.waiting = []
                    WebView.scripts(view.configuration.userContentController)  // le trousseau est lisible maintenant
                    view.load(URLRequest(url: self.home))
                }
            }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let text = message.body as? String, let data = text.data(using: .utf8) else { return }
            // {type:'settings'} : bouton « Régler » de Ma routine ; sinon le planning
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["type"] as? String == "scan" {
                // Bouton « Prendre en photo » du site : scanner de documents d'iOS (DocScanner.swift)
                DocScanner.shared.start(id: (obj["id"] as? String) ?? "", web: message.webView, local: obj["local"] as? Bool == true)
                return
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let type = obj["type"] as? String,
               type == "scanPending" || type == "scanTaken" {
                // Scan récupéré après un rechargement de la page, puis confirmé
                if type == "scanPending" { DocScanner.shared.resendPending(web: message.webView) } else { DocScanner.shared.taken((obj["id"] as? String) ?? "") }
                return
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["type"] as? String == "settings" {
                NativeUI.shared.settings = true
                return
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["type"] as? String == "lessonImage" {
                // Leçon reconstituée (morceaux collés) : enregistrée dans Photos ou imprimée
                guard let uri = obj["data"] as? String, let comma = uri.firstIndex(of: ","),
                      let bytes = Data(base64Encoded: String(uri[uri.index(after: comma)...])), let image = UIImage(data: bytes) else { return }
                let name = (obj["name"] as? String) ?? "Leçon"
                if obj["action"] as? String == "print" { printLesson(image, name: name) } else { saveLesson(image) }
                return
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let type = obj["type"] as? String, type == "nav" || type == "navStop" {
                // Navigation lancée ou arrêtée sur le site : guidage dans l'activité en direct (NavGuide.swift)
                if type == "nav" { NavGuide.shared.start(data) } else { NavGuide.shared.stop() }
                return
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["type"] as? String == "menu" {
                // Menus de la cantine lus sur Pronote : pour Siri (« on mange quoi à la cantine »)
                if (try? JSONDecoder().decode(Menu.self, from: data)) != nil { UserDefaults.standard.set(data, forKey: "menu") }
                return
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["type"] as? String == "grades" {
                // Moyennes et dernières notes : pour Siri (« c'est quoi ma moyenne »)
                Grades.save(data)
                return
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["type"] as? String == "auth" {
                // Session du site : copie de secours dans le trousseau
                if let items = obj["items"] as? [String: String] {
                    Session.save(items)
                    if let controller = message.webView?.configuration.userContentController { WebView.scripts(controller) }
                }
                return
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["type"] as? String == "focus" {
                if let key = obj["key"] as? String { Inbox.shared.link(key) }
                return
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["type"] as? String == "charge" {
                // Recharge intelligente activée : l'app envoie le pourcentage de la batterie (Battery.swift)
                if let key = obj["key"] as? String { Battery.shared.link(key) }
                return
            }
            Routine.shared.receive(data)
        }

        /// Leçon dans Photos (iOS demande l'accord la première fois)
        private func saveLesson(_ image: UIImage) {
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    DispatchQueue.main.async { self.notice("NoteFlow n’a pas accès à Photos : Réglages › NoteFlow › Photos.") }
                    return
                }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.creationRequestForAsset(from: image)
                }) { ok, _ in
                    DispatchQueue.main.async { self.notice(ok ? "Leçon enregistrée dans Photos." : "La leçon n’a pas pu être enregistrée.") }
                }
            }
        }

        /// Leçon imprimée : une longue image coupée en pages A4, à la largeur de la page
        private func printLesson(_ image: UIImage, name: String) {
            let page = CGRect(x: 0, y: 0, width: 595, height: 842), margin: CGFloat = 24
            let width = page.width - 2 * margin, room = page.height - 2 * margin
            let scale = width / image.size.width
            let total = image.size.height * scale
            let pdf = UIGraphicsPDFRenderer(bounds: page).pdfData { ctx in
                var y: CGFloat = 0
                repeat {
                    ctx.beginPage()
                    let clip = CGRect(x: margin, y: margin, width: width, height: room)
                    ctx.cgContext.saveGState()
                    ctx.cgContext.clip(to: clip)
                    image.draw(in: CGRect(x: margin, y: margin - y, width: width, height: total))
                    ctx.cgContext.restoreGState()
                    y += room
                } while y < total - 1
            }
            let info = UIPrintInfo(dictionary: nil)
            info.outputType = .general
            info.jobName = name
            let printer = UIPrintInteractionController.shared
            printer.printInfo = info
            printer.printingItem = pdf
            printer.present(animated: true)
        }

        private func notice(_ text: String) {
            let alert = UIAlertController(title: nil, message: text, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert) {}
        }

        /// Autres sites (Prépa Basket, Pronote, cartes) : dans Safari.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Seul le site est lié à l'app : toute page d'un autre domaine (lien ou redirection) s'ouvre dans Safari
            if let target = action.request.url, action.targetFrame?.isMainFrame ?? true,
               target.host != nil, target.host != home.host {
                UIApplication.shared.open(target)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        /// Page chargée : la notification touchée pendant le lancement ouvre sa page.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let target = WebView.pending else { return }
            WebView.pending = nil
            // Le site lit sa session avant d'afficher : la page demandée s'ouvre une fois l'app prête
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { WebView.go(webView, target) }
        }

        /// Page tuée par iOS (mémoire, par exemple pendant le scanner de documents) : rechargée au lieu d'un écran blanc ;
        /// le scan en attente est redemandé par la page au chargement
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            webView.reload()
        }

        /// `target="_blank"` : même règle, le site dans la vue, le reste dans Safari.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let target = action.request.url {
                if target.host == home.host { webView.load(action.request) } else { UIApplication.shared.open(target) }
            }
            return nil
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
            present(alert, or: completionHandler)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Annuler", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
            present(alert) { completionHandler(false) }
        }

        private func present(_ alert: UIAlertController, or fallback: @escaping () -> Void) {
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            guard var top = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController else { fallback(); return }
            while let shown = top.presentedViewController { top = shown }
            top.present(alert, animated: true)
        }
    }
}
