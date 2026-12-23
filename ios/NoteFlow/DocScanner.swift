import SwiftUI
import UIKit
import VisionKit
import WebKit

/// Scanner de documents d'iOS (VisionKit) pour les boutons « Prendre en photo » du site : détection des bords,
/// redressement de la page, contraste, plusieurs pages d'affilée. Les pages sont renvoyées au site en JPEG (base64).
final class DocScanner: NSObject, VNDocumentCameraViewControllerDelegate {
    static let shared = DocScanner()
    private var id = ""
    private weak var web: WKWebView?
    /// Dernier scan pas encore récupéré par la page : si elle s'est rechargée pendant le scan (mémoire, mise à jour du site),
    /// elle le redemande au chargement (« scanPending ») et confirme quand elle l'a (« scanTaken »)
    private var pending: (id: String, pages: [String], local: [String: Any]?)?
    private var wantsLocal = false
    private var generation = UUID()
    /// Réponse directe à la page (canal « nfscan », message avec réponse) : pas de gros script à évaluer
    private var done: (([String]) -> Void)?

    /// Ouvre le scanner ; le site reçoit les pages par `window.noteflowScan(id, [data:image/jpeg;base64,…])` (liste vide si annulé).
    func start(id: String, web: WKWebView?, local: Bool = false, done: (([String]) -> Void)? = nil) {
        self.done?([])  // un scan précédent jamais terminé : sa page n'attend plus
        generation = UUID()
        wantsLocal = local && (UserDefaults.standard.object(forKey: "fastLessonScan") as? Bool ?? true)
        self.id = id
        self.web = web
        self.done = done
        guard VNDocumentCameraViewController.isSupported, let top = Self.topController() else {
            reply([])
            return
        }
        let controller = VNDocumentCameraViewController()
        controller.delegate = self
        top.present(controller, animated: true)
        Relecture.warm()                      // le modèle de français se charge pendant que la photo est prise
    }

    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
        // Les images sont traitées une fois le scanner fermé (la caméra a rendu sa mémoire), une page à la fois, en miniature
        // directe (preparingThumbnail) : avec la caméra encore ouverte et plusieurs pages pleine résolution, iOS fermait l'app
        let count = min(scan.pageCount, 6)
        let scanID = generation
        let readText = wantsLocal
        controller.dismiss(animated: true) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var pages: [String] = []
                var images: [UIImage] = []
                for i in 0..<count {
                    autoreleasepool {
                        let original = scan.imageOfPage(at: i)
                        let image = Self.straight(Self.thumbnail(original, maxSide: 1800)).image  // remise dans le bon sens
                        if let data = image.jpegData(compressionQuality: 0.8) {
                            pages.append("data:image/jpeg;base64," + data.base64EncodedString())
                            // Lecture en plus haute définition (petite écriture) ; 1800 px au-delà de 3 pages (mémoire)
                            if readText { images.append(image) }  // 1800 px : la haute définition lisait moins bien l'écriture
                        }
                    }
                }
                let result = pages
                guard readText, !images.isEmpty else {
                    DispatchQueue.main.async {
                        guard let self, self.generation == scanID else { return }
                        self.reply(result)
                    }
                    return
                }
                // Lecture sur l'iPhone, toutes les pages en même temps, en 5 s environ : la première lecture de chaque page est
                // toujours faite, les relectures seulement s'il reste du temps. Pas de Gemini : le site garde cette lecture.
                // Filet de sécurité seulement si la lecture plante ou bloque (20 s) : les photos partent alors sans elle.
                // `answered` n'est touché que sur le fil principal.
                var answered = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                    guard let self, self.generation == scanID, !answered else { return }
                    answered = true
                    self.reply(result, local: ["error": "lecture sur l'iPhone trop longue (plus de 20 s)"])
                }
                let started = ProcessInfo.processInfo.systemUptime
                var slots = [HandwritingReader.Page?](repeating: nil, count: images.count)
                var errors = [String]()
                let lock = NSLock()
                DispatchQueue.concurrentPerform(iterations: images.count) { i in
                    autoreleasepool {
                        let left = max(0.5, 4.5 - (ProcessInfo.processInfo.systemUptime - started))
                        do {
                            let reading = try HandwritingReader.page(images[i], budget: left)
                            lock.lock(); slots[i] = reading; lock.unlock()
                        } catch {
                            lock.lock(); errors.append("page \(i + 1) : \(error.localizedDescription)"); lock.unlock()
                        }
                    }
                }
                let readings = slots.compactMap { $0 }
                let wall = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                // Sans lecture complète, la raison part au site (affichée sur l'écran du scan) au lieu de rien
                var local: [String: Any] = readings.count == images.count
                    ? HandwritingReader.payload(readings) ?? ["error": "aucun texte lu sur une des pages"]
                    : ["error": errors.first ?? "lecture impossible"]
                local["wall"] = wall
                DispatchQueue.main.async {
                    guard let self, self.generation == scanID, !answered else { return }
                    answered = true
                    self.reply(result, local: local)
                }
            }
        }
    }

    private static func thumbnail(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxSide else { return image }
        let scale = maxSide / longest
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        return image.preparingThumbnail(of: size) ?? resized(image, maxSide: maxSide)
    }

    func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
        controller.dismiss(animated: true)
        reply([])
    }

    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
        controller.dismiss(animated: true)
        reply([])
    }

    private func reply(_ pages: [String], local: [String: Any]? = nil) {
        pending = pages.isEmpty ? nil : (id, pages, local)
        if let done {
            self.done = nil
            done(pages)
        } else {
            send("noteflowScan", id, pages, local)
        }
    }

    /// Scan pas encore récupéré (page rechargée pendant le scan), pour le canal « nfscan »
    func pendingScan() -> [String: Any]? {
        guard let p = pending else { return nil }
        var result: [String: Any] = ["id": p.id, "pages": p.pages]
        if let local = p.local { result["local"] = local }
        return result
    }

    /// La page (rechargée) demande un scan en attente
    func resendPending(web: WKWebView?) {
        if let web { self.web = web }
        guard let p = pending else { return }
        send("noteflowScanPending", p.id, p.pages, p.local)
    }

    /// La page a bien reçu ce scan : on l'oublie
    func taken(_ id: String) {
        if pending?.id == id { pending = nil }
    }

    private func send(_ fn: String, _ id: String, _ pages: [String], _ local: [String: Any]?) {
        guard let idData = try? JSONSerialization.data(withJSONObject: [id]),
              let pagesData = try? JSONSerialization.data(withJSONObject: pages),
              let idJSON = String(data: idData, encoding: .utf8), let pagesJSON = String(data: pagesData, encoding: .utf8) else { return }
        let extra = local.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            .flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        // `idJSON` est un tableau d'un élément : on en tire la chaîne côté page
        web?.evaluateJavaScript("window.\(fn) && window.\(fn)(\(idJSON)[0], \(pagesJSON), \(extra));", completionHandler: nil)
    }

    /// Canal « nfscan » : `await webkit.messageHandlers.nfscan.postMessage({action, id})` renvoie directement les pages
    final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            let body = message.body as? [String: Any] ?? [:]
            let id = body["id"] as? String ?? ""
            switch body["action"] as? String {
            case "pending": replyHandler(DocScanner.shared.pendingScan(), nil)
            case "taken": DocScanner.shared.taken(id); replyHandler(true, nil)
            case "read":
                // Photo importée (pas passée par le scanner) : lue sur l'iPhone comme une page scannée, réponse = sa lecture
                let data = (body["data"] as? String).flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
                DispatchQueue.global(qos: .userInitiated).async {
                    let started = ProcessInfo.processInfo.systemUptime
                    var local: [String: Any]
                    if let data, let image = UIImage(data: data) {
                        let (small, turn) = DocScanner.straight(DocScanner.resized(image, maxSide: 1800))
                        do {
                            let page = try HandwritingReader.page(small, budget: 4.5)
                            local = HandwritingReader.payload([page]) ?? ["error": "aucun texte lu sur cette photo"]
                        } catch { local = ["error": error.localizedDescription] }
                        local["turn"] = turn   // le site tourne sa photo pareil : les cadres lus tombent au bon endroit
                    } else { local = ["error": "photo illisible"] }
                    local["wall"] = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                    DispatchQueue.main.async { replyHandler(local, nil) }
                }
            case "lines":
                // Images de lignes déjà lues, pour apprendre d'un mot corrigé
                let ids = (body["ids"] as? [String] ?? []).prefix(80)
                DispatchQueue.global(qos: .userInitiated).async {
                    var out = [String: String]()
                    for i in ids { if let d = HandModel.image(i) { out[i] = d.base64EncodedString() } }
                    DispatchQueue.main.async { replyHandler(out, nil) }
                }
            case "turn":
                // Photo sans lecture (dictée, schéma…) : seulement de combien la tourner pour qu'elle soit droite
                let data = (body["data"] as? String).flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
                DispatchQueue.global(qos: .userInitiated).async {
                    let turn = data.flatMap(UIImage.init(data:)).map { DocScanner.straight(DocScanner.resized($0, maxSide: 1800)).turn } ?? 0
                    DispatchQueue.main.async { replyHandler(["turn": turn], nil) }
                }
            case "calib":
                // Calibrage : les lignes manuscrites d'une photo, avec leur image et ce que le modèle a lu
                let data = (body["data"] as? String).flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
                DispatchQueue.global(qos: .userInitiated).async {
                    var out: [String: Any] = ["error": "photo illisible"]
                    if let data, let image = UIImage(data: data) {
                        let small = DocScanner.straight(DocScanner.resized(image, maxSide: 1800)).image
                        let lines: [[String: Any]] = small.cgImage.map(HandModel.read)?.filter { $0.confidence >= 0.55 }.compactMap { l in
                            guard let d = HandModel.image(l.id) else { return nil }
                            return ["id": l.id, "text": l.text, "sure": l.confidence, "img": d.base64EncodedString()]
                        } ?? []
                        out = HandModel.available ? ["lines": lines] : ["error": "modèle d'écriture absent"]
                    }
                    DispatchQueue.main.async { replyHandler(out, nil) }
                }
            default:
                // La réponse ne doit partir qu'une fois (sinon WebKit ferme l'app)
                var replied = false
                DocScanner.shared.start(id: id, web: message.webView, local: body["local"] as? Bool == true) { pages in
                    guard !replied else { return }
                    replied = true
                    if !pages.isEmpty, let p = DocScanner.shared.pending, p.id == id, let local = p.local {
                        replyHandler(["pages": pages, "local": local] as [String: Any], nil)
                    } else { replyHandler(pages, nil) }
                }
            }
        }
    }

    /// Page remise dans le bon sens, et de combien elle a été tournée
    static func straight(_ image: UIImage) -> (image: UIImage, turn: Int) {
        let image = upright(image)
        guard let cg = image.cgImage else { return (image, 0) }
        let found = HandwritingReader.straight(cg)
        return (UIImage(cgImage: found.image), found.turn)
    }

    static func upright(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }
    }

    static func resized(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxSide else { return image }
        let scale = maxSide / longest
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    private static func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene?.windows.first?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}
