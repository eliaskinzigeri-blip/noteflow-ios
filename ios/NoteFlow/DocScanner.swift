import SwiftUI
import UIKit
import VisionKit
import WebKit
import PhotosUI

/// Étape 0 uniquement. Le site reçoit toujours une liste vide.
final class DocScanner: NSObject, VNDocumentCameraViewControllerDelegate, PHPickerViewControllerDelegate {
    static let shared = DocScanner()
    private var busy = false

    func start(id: String, web: WKWebView?, done: (([String]) -> Void)? = nil) {
        if let done { done([]) }
        else if let data = try? JSONEncoder().encode(id), let arg = String(data: data, encoding: .utf8) {
            web?.evaluateJavaScript("window.noteflowScan?.(\(arg), [])", completionHandler: nil)
        }
        guard !busy, let top = Self.topController() else { return }
        let menu = UIAlertController(title: "Lecture locale", message: "Aucune photo envoyée au site. Pour tester une photo, choisis-la ici.", preferredStyle: .alert)
        if VNDocumentCameraViewController.isSupported {
            menu.addAction(UIAlertAction(title: "Scanner", style: .default) { _ in
                let camera = VNDocumentCameraViewController()
                camera.delegate = self
                top.present(camera, animated: true)
            })
        }
        menu.addAction(UIAlertAction(title: "Choisir une photo", style: .default) { _ in
            var config = PHPickerConfiguration()
            config.filter = .images
            config.selectionLimit = 1
            let picker = PHPickerViewController(configuration: config)
            picker.delegate = self
            top.present(picker, animated: true)
        })
        menu.addAction(UIAlertAction(title: "Ajouter une correction", style: .default) { _ in self.addPair() })
        menu.addAction(UIAlertAction(title: "Mes corrections", style: .default) { _ in self.edit() })
        menu.addAction(UIAlertAction(title: "Fermer", style: .cancel))
        top.present(menu, animated: true)
    }

    private func addPair() {
        let box = UIAlertController(title: "Ajouter une correction", message: "Utilise un exemple hors des cinq photos de test.", preferredStyle: .alert)
        for label in ["Mot lu", "Mot correct"] {
            box.addTextField { field in
                field.placeholder = label
                field.autocorrectionType = .no
                field.autocapitalizationType = .none
                field.smartQuotesType = .no
            }
        }
        box.addAction(UIAlertAction(title: "Annuler", style: .cancel))
        box.addAction(UIAlertAction(title: "Enregistrer", style: .default) { [weak box] _ in
            guard let fields = box?.textFields else { return }
            let pair = fields.map { ($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            guard !pair.contains("") else { self.addPair(); return }
            var map = HandwritingReader.corrections
            map[pair[0]] = pair[1]
            UserDefaults.standard.set(map, forKey: "NoteFlow.localCorrections")
        })
        Self.topController()?.present(box, animated: true)
    }

    private func edit(_ draft: String? = nil) {
        let data = try? JSONEncoder().encode(HandwritingReader.corrections)
        let box = UIAlertController(title: "Mes corrections", message: draft == nil ?
            #"Colle un dictionnaire JSON, par exemple {"maisonn":"maison"}. Pour effacer, écris {}."# :
            "Format incorrect. Vérifie les guillemets et les virgules.", preferredStyle: .alert)
        box.addTextField { field in
            field.smartQuotesType = .no
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.text = draft ?? data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        }
        box.addAction(UIAlertAction(title: "Enregistrer", style: .default) { [weak box] _ in
            let value = box?.textFields?.first?.text ?? ""
            do { try HandwritingReader.save(value) }
            catch { self.edit(value) }
        })
        box.addAction(UIAlertAction(title: "Annuler", style: .cancel))
        Self.topController()?.present(box, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true) {
            guard let provider = results.first?.itemProvider else { return }
            self.busy = true
            provider.loadObject(ofClass: UIImage.self) { item, _ in
                guard let image = item as? UIImage else {
                    DispatchQueue.main.async { self.show("Photo indisponible. Vérifie qu’elle est sur l’iPhone.") }
                    return
                }
                self.process(1) { _ in image }
            }
        }
    }

    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
        busy = true
        controller.dismiss(animated: true) {
            self.process(min(scan.pageCount, 6)) { scan.imageOfPage(at: $0) }
        }
    }

    private func process(_ count: Int, imageAt: @escaping (Int) -> UIImage) {
        DispatchQueue.global(qos: .userInitiated).async {
            let map = HandwritingReader.corrections
            var pages = [String]()
            for i in 0..<count {
                autoreleasepool {
                    let start = ProcessInfo.processInfo.systemUptime
                    do {
                        let image = Self.thumbnail(imageAt(i), maxSide: 1800)
                        let text = try HandwritingReader.readPage(image, corrections: map)
                        let seconds = ProcessInfo.processInfo.systemUptime - start
                        let time = String(format: "%.2f s", seconds)
                        pages.append("Page \(i+1) · \(time)\n" + (text.isEmpty ? "Aucun texte détecté." : text))
                    } catch { pages.append("Page \(i+1) · " + error.localizedDescription) }
                }
            }
            let report = pages.joined(separator: "\n\n")
            DispatchQueue.main.async { self.show(report) }
        }
    }

    private func show(_ report: String) {
        busy = false
        let box = UIAlertController(title: "Résultat sur l’iPhone", message: report, preferredStyle: .alert)
        box.addAction(UIAlertAction(title: "Copier sur cet iPhone", style: .default) { _ in
            UIPasteboard.general.setItems([["public.utf8-plain-text": report]], options: [.localOnly: true])
        })
        box.addAction(UIAlertAction(title: "Fermer", style: .cancel))
        Self.topController()?.present(box, animated: true)
    }

    func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
        controller.dismiss(animated: true)
    }
    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
        controller.dismiss(animated: true) { self.show(error.localizedDescription) }
    }
    func pendingScan() -> [String:Any]? { nil }
    func resendPending(web: WKWebView?) {}
    func taken(_ id: String) {}

    private static func thumbnail(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxSide else { return image }
        let scale = maxSide / longest
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        return image.preparingThumbnail(of: size) ?? resized(image, maxSide: maxSide)
    }

    final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            let body = message.body as? [String: Any] ?? [:]
            let id = body["id"] as? String ?? ""
            switch body["action"] as? String {
            case "pending": replyHandler(DocScanner.shared.pendingScan(), nil)
            case "taken": DocScanner.shared.taken(id); replyHandler(true, nil)
            default:
                // La réponse ne doit partir qu'une fois (sinon WebKit ferme l'app)
                var replied = false
                DocScanner.shared.start(id: id, web: message.webView) { pages in
                    guard !replied else { return }
                    replied = true
                    replyHandler(pages, nil)
                }
            }
        }
    }

    private static func resized(_ image: UIImage, maxSide: CGFloat) -> UIImage {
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
