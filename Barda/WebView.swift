import SwiftUI
import WebKit

/// La coquille : l'app web telle quelle, plus un pont d'impression.
///
/// Rien de l'interface n'est réécrit ici. Le natif n'apporte que ce que Safari
/// refuse, le Bluetooth, et le site continue d'être mis à jour par un simple
/// `git push`, sans repasser par l'App Store.
struct WebView: UIViewRepresentable {
    let url: URL
    @Binding var loadError: String?
    @Binding var toast: String?
    @Binding var isLoading: Bool
    @Binding var pageShown: Bool
    let reloadToken: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        controller.add(context.coordinator, name: "barda")
        // Le site teste `window.__bardaNative` pour proposer l'impression directe.
        controller.addUserScript(WKUserScript(
            source: "window.__bardaNative = true;",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true))

        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.allowsInlineMediaPlayback = true                       // scanner sans plein écran
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .default()                          // la session survit au redémarrage

        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        web.scrollView.contentInsetAdjustmentBehavior = .never
        #if DEBUG
        if #available(iOS 16.4, *) { web.isInspectable = true }
        #endif

        let refresh = UIRefreshControl()
        refresh.addTarget(context.coordinator, action: #selector(Coordinator.pullToRefresh(_:)), for: .valueChanged)
        web.scrollView.refreshControl = refresh

        context.coordinator.webView = web
        context.coordinator.reloadToken = reloadToken
        context.coordinator.observeLoading(of: web)
        context.coordinator.load(url, in: web)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.parent = self
        // Seul le jeton relance : `web.url` peut être nil après un échec, et s'y fier
        // risquerait de recharger à chaque rafraîchissement de la vue.
        if context.coordinator.reloadToken != reloadToken {
            context.coordinator.reloadToken = reloadToken
            context.coordinator.load(url, in: web)
        }
    }

    // MARK: - Coordinateur

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        /// Remis à jour par `updateUIView` : garder celui du lancement ferait refuser
        /// la caméra du scanner après un changement de serveur.
        fileprivate(set) var parent: WebView
        /// Un pilote par imprimante déjà utilisée. Celui par défaut est créé tout
        /// de suite : iOS demande l'autorisation Bluetooth au lancement, comme avant.
        private var printers: [String: LabelPrinter] = [:]
        weak var webView: WKWebView?
        var reloadToken = -1
        private var loadingObservation: NSKeyValueObservation?

        init(_ parent: WebView) {
            self.parent = parent
            super.init()
            _ = driver(for: Printers.defaultID)
        }

        private func driver(for id: String) -> LabelPrinter? {
            if let existing = printers[id] { return existing }
            guard let made = Printers.make(id) else { return nil }
            printers[id] = made
            return made
        }

        @objc func pullToRefresh(_ sender: UIRefreshControl) {
            webView?.reload()
        }

        // MARK: chargement

        func load(_ url: URL, in web: WKWebView) {
            // « mac.local:3210 » se lit comme un schéma inconnu : WebKit l'ignore sans
            // signaler d'erreur, et l'attente ne finirait jamais.
            guard ["http", "https"].contains(url.scheme?.lowercased()) else {
                DispatchQueue.main.async {
                    self.parent.isLoading = false
                    self.parent.loadError = "L'adresse doit commencer par http:// ou https://."
                }
                return
            }
            web.load(URLRequest(url: url))
        }

        // MARK: liens

        /// Le site configuré, à l'exclusion de tout autre. Passer de http à https sur
        /// le même nom compte comme le même site : c'est ce que fait une redirection.
        private func isBarda(scheme: String?, host: String?, port: Int?) -> Bool {
            let site = parent.url
            guard let host, let scheme = scheme?.lowercased(),
                  host.lowercased() == site.host?.lowercased() else { return false }
            func normalized(_ port: Int?, _ scheme: String?) -> Int {
                if let port, port > 0 { return port }
                return scheme == "https" ? 443 : 80
            }
            if scheme == "https", normalized(port, scheme) == 443 { return true }
            return scheme == site.scheme?.lowercased()
                && normalized(port, scheme) == normalized(site.port, scheme)
        }

        private func isBarda(_ url: URL) -> Bool {
            isBarda(scheme: url.scheme, host: url.host, port: url.port)
        }

        private func isBarda(_ origin: WKSecurityOrigin) -> Bool {
            isBarda(scheme: origin.protocol, host: origin.host, port: origin.port)
        }

        /// Un lien vers un autre site s'ouvre dans Safari, un numéro ou un e-mail dans
        /// son app. Les redirections (une page de connexion, par exemple) restent ici.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { return decisionHandler(.cancel) }
            switch url.scheme?.lowercased() {
            case "http", "https":
                if action.navigationType == .linkActivated, !isBarda(url) {
                    UIApplication.shared.open(url)
                    decisionHandler(.cancel)
                } else {
                    decisionHandler(.allow)
                }
            case "mailto", "tel":
                if action.navigationType == .linkActivated { UIApplication.shared.open(url) }
                decisionHandler(.cancel)
            case "about", "blob", "data":
                decisionHandler(.allow)
            default:
                decisionHandler(.cancel)
            }
        }

        /// `target="_blank"` : sans cette méthode, WKWebView ignore le toucher. Un
        /// document de Barda s'ouvre sur place (glisser depuis le bord pour revenir).
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard let url = action.request.url, ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
            if isBarda(url) {
                webView.load(action.request)
            } else if action.navigationType == .linkActivated {
                UIApplication.shared.open(url)
            }
            return nil
        }

        func observeLoading(of web: WKWebView) {
            loadingObservation = web.observe(\.isLoading) { [weak self] web, _ in
                // Hors de la mise à jour SwiftUI en cours, qui interdit de modifier l'état.
                DispatchQueue.main.async { self?.parent.isLoading = web.isLoading }
            }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            parent.pageShown = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.scrollView.refreshControl?.endRefreshing()
            parent.loadError = nil
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            fail(error, webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            fail(error, webView)
        }

        private func fail(_ error: Error, _ webView: WKWebView) {
            webView.scrollView.refreshControl?.endRefreshing()
            let ns = error as NSError
            guard ns.code != NSURLErrorCancelled else { return }
            parent.loadError = ns.localizedDescription
            // Un échec immédiat peut survenir sans que `isLoading` ait changé.
            parent.isLoading = false
        }

        // La caméra du scanner passe par getUserMedia : sans cette autorisation
        // explicite, WKWebView refuse par défaut et le scan reste noir.
        func webView(_ webView: WKWebView,
                     requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo,
                     type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(type == .camera && isBarda(origin) ? .grant : .deny)
        }

        // MARK: pont

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, isBarda(message.frameInfo.securityOrigin),
                  let body = message.body as? [String: Any],
                  let id = body["id"] as? String else { return }

            switch body["action"] as? String {
            case "print":
                let printerID = body["printer"] as? String ?? Printers.defaultID
                guard let printer = driver(for: printerID) else {
                    reply(id, ok: false, message: Printers.Failure.unknown(printerID).localizedDescription)
                    return
                }
                guard let base64 = body["raster"] as? String,
                      let raster = Data(base64Encoded: base64),
                      let rows = body["rows"] as? Int, (1...0xffff).contains(rows) else {
                    reply(id, ok: false, message: "étiquette illisible")
                    return
                }
                // Une trame faite pour une autre tête sortirait déformée : on refuse.
                let bytesPerRow = body["bytesPerRow"] as? Int ?? printer.bytesPerRow
                guard bytesPerRow == printer.bytesPerRow, raster.count == rows * printer.bytesPerRow else {
                    reply(id, ok: false, message: Printers.Failure.badRaster(printer.name).localizedDescription)
                    return
                }
                // Le site s'arrête à 20 exemplaires.
                let copies = min(max(body["copies"] as? Int ?? 1, 1), 20)
                let density = UInt8(clamping: body["density"] as? Int ?? 2)

                printer.print(rows: rows, raster: raster, copies: copies, density: density) { [weak self] step in
                    DispatchQueue.main.async { self?.parent.toast = step }
                } completion: { [weak self] result in
                    DispatchQueue.main.async {
                        self?.parent.toast = nil
                        switch result {
                        case .success:
                            self?.reply(id, ok: true, message: "Imprimé")
                        case .failure(let error):
                            self?.reply(id, ok: false, message: error.localizedDescription)
                        }
                    }
                }

            case "disconnect":
                printers.values.forEach { $0.disconnect() }
                reply(id, ok: true, message: "déconnecté")

            default:
                reply(id, ok: false, message: "action inconnue")
            }
        }

        private func reply(_ id: String, ok: Bool, message: String) {
            // Une impression dure plusieurs secondes : la page a pu changer entre-temps.
            guard let webView, let url = webView.url, isBarda(url) else { return }
            webView.callAsyncJavaScript(
                "window.__bardaReply && window.__bardaReply(id, ok, message)",
                arguments: ["id": id, "ok": ok, "message": message],
                in: nil, in: .page)
        }
    }
}
