import UIKit
import WebKit
import Network

/// Controlador principal de La Mayorista Móvil en iPhone.
/// Pide el código de emparejamiento (LMT-XXXX-XXXX-XXXX) la primera vez,
/// busca automáticamente la caja por internet o Wi-Fi local y carga la interfaz móvil.
final class MainViewController: UIViewController, WKNavigationDelegate {
    private var webView: WKWebView!
    private var setupOverlay: UIView!
    private var codeField: UITextField!
    private var statusLabel: UILabel!
    private var connectButton: UIButton!
    private let pathMonitor = NWPathMonitor()

    private let prefs = UserDefaults.standard
    private let keyCode = "lmt_pairing_code"
    private let keyLastUrl = "lmt_last_server_url"

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .lightContent
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 8/255, green: 8/255, blue: 11/255, alpha: 1.0)
        setupWebView()
        setupPairingOverlay()
        startNetworkMonitor()
        AlertManager.shared.onChangeBox = { [weak self] in self?.resetBox() }

        let savedCode = prefs.string(forKey: keyCode) ?? ""
        if !savedCode.isEmpty {
            codeField.text = savedCode
            connectToBox(rawInput: savedCode)
        }
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.addUserScript(AlertManager.bridgeUserScript)
        config.userContentController.add(AlertManager.shared, name: "lmtBridge")

        webView = WKWebView(frame: view.bounds, configuration: config)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 8/255, green: 8/255, blue: 11/255, alpha: 1.0)
        webView.scrollView.backgroundColor = webView.backgroundColor
        view.addSubview(webView)
        AlertManager.shared.webView = webView
    }

    private func setupPairingOverlay() {
        setupOverlay = UIView(frame: view.bounds)
        setupOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        setupOverlay.backgroundColor = UIColor(red: 8/255, green: 8/255, blue: 11/255, alpha: 1.0)

        let card = UIView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = UIColor(red: 18/255, green: 18/255, blue: 24/255, alpha: 1.0)
        card.layer.cornerRadius = 20
        card.layer.borderWidth = 1
        card.layer.borderColor = UIColor(white: 1.0, alpha: 0.12).cgColor

        let badge = UILabel()
        badge.text = "LA MAYORISTA DEL TENIS · iOS"
        badge.font = UIFont.systemFont(ofSize: 11, weight: .bold)
        badge.textColor = UIColor(red: 217/255, green: 255/255, blue: 67/255, alpha: 1.0)
        badge.textAlignment = .center

        let title = UILabel()
        title.text = "Conectar con la caja"
        title.font = UIFont.systemFont(ofSize: 22, weight: .heavy)
        title.textColor = .white
        title.textAlignment = .center

        let subtitle = UILabel()
        subtitle.text = "Escribe el código de emparejamiento que aparece en el computador del local (Ajustes → Confirmar desde internet)."
        subtitle.font = UIFont.systemFont(ofSize: 13, weight: .regular)
        subtitle.textColor = UIColor(white: 0.65, alpha: 1.0)
        subtitle.numberOfLines = 0
        subtitle.textAlignment = .center

        codeField = UITextField()
        codeField.placeholder = "LMT-XXXX-XXXX-XXXX"
        codeField.font = UIFont.monospacedSystemFont(ofSize: 16, weight: .bold)
        codeField.textColor = .white
        codeField.tintColor = UIColor(red: 217/255, green: 255/255, blue: 67/255, alpha: 1.0)
        codeField.backgroundColor = UIColor(red: 26/255, green: 26/255, blue: 34/255, alpha: 1.0)
        codeField.layer.cornerRadius = 12
        codeField.textAlignment = .center
        codeField.autocapitalizationType = .allCharacters
        codeField.autocorrectionType = .no
        codeField.heightAnchor.constraint(equalToConstant: 48).isActive = true

        connectButton = UIButton(type: .system)
        connectButton.setTitle("Vincular iPhone", for: .normal)
        connectButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .bold)
        connectButton.setTitleColor(UIColor(red: 8/255, green: 8/255, blue: 11/255, alpha: 1.0), for: .normal)
        connectButton.backgroundColor = UIColor(red: 217/255, green: 255/255, blue: 67/255, alpha: 1.0)
        connectButton.layer.cornerRadius = 12
        connectButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        connectButton.addTarget(self, action: #selector(onTapConnect), for: .touchUpInside)

        statusLabel = UILabel()
        statusLabel.text = ""
        statusLabel.font = UIFont.systemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = UIColor(red: 1.0, green: 0.36, blue: 0.36, alpha: 1.0)
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center

        let stack = UIStackView(arrangedSubviews: [badge, title, subtitle, codeField, connectButton, statusLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.spacing = 14

        card.addSubview(stack)
        setupOverlay.addSubview(card)
        view.addSubview(setupOverlay)

        NSLayoutConstraint.activate([
            card.centerYAnchor.constraint(equalTo: setupOverlay.centerYAnchor),
            card.centerXAnchor.constraint(equalTo: setupOverlay.centerXAnchor),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: setupOverlay.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(lessThanOrEqualTo: setupOverlay.trailingAnchor, constant: -20),

            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 26),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -26),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -22)
        ])
    }

    @objc private func onTapConnect() {
        view.endEditing(true)
        let raw = (codeField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        connectToBox(rawInput: raw)
    }

    private func connectToBox(rawInput: String) {
        guard !rawInput.isEmpty else {
            statusLabel.text = "Escribe el código LMT-XXXX-XXXX-XXXX o la dirección de la caja."
            return
        }
        statusLabel.textColor = UIColor(white: 0.75, alpha: 1.0)
        statusLabel.text = "Buscando la caja…"
        connectButton.isEnabled = false

        let topic = Rendezvous.topicFromCode(rawInput)
        if !topic.isEmpty {
            Rendezvous.lookup(code: rawInput) { [weak self] lookup in
                guard let self = self else { return }
                if !lookup.hasTarget {
                    DispatchQueue.main.async {
                        self.connectButton.isEnabled = true
                        self.statusLabel.textColor = UIColor(red: 1.0, green: 0.36, blue: 0.36, alpha: 1.0)
                        self.statusLabel.text = lookup.detail.isEmpty ? "No se encontró la caja activa." : lookup.detail
                    }
                    return
                }
                Connector.selectBestRoute(publicUrl: lookup.url, lanUrls: lookup.lan) { probe in
                    DispatchQueue.main.async {
                        self.connectButton.isEnabled = true
                        guard let probe = probe else {
                            self.statusLabel.textColor = UIColor(red: 1.0, green: 0.36, blue: 0.36, alpha: 1.0)
                            self.statusLabel.text = "La caja no responde. Verifica que la app esté abierta en el computador."
                            return
                        }
                        self.prefs.set(rawInput.uppercased(), forKey: self.keyCode)
                        self.prefs.set(probe.baseUrl, forKey: self.keyLastUrl)
                        self.openMobileApp(baseUrl: probe.baseUrl, topic: topic)
                    }
                }
            }
            return
        }

        let normalized = rawInput.hasPrefix("http") ? rawInput : "https://\(rawInput)"
        Connector.probeHealth(baseUrl: normalized) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.connectButton.isEnabled = true
                if ok {
                    self.prefs.set(rawInput, forKey: self.keyCode)
                    self.prefs.set(normalized, forKey: self.keyLastUrl)
                    self.openMobileApp(baseUrl: normalized, topic: "")
                } else {
                    self.statusLabel.textColor = UIColor(red: 1.0, green: 0.36, blue: 0.36, alpha: 1.0)
                    self.statusLabel.text = "No se pudo conectar con esa dirección."
                }
            }
        }
    }

    private func openMobileApp(baseUrl: String, topic: String) {
        let clean = baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let suffix = topic.isEmpty ? "" : "?topic=\(topic)"
        guard let url = URL(string: "\(clean)/mobile.html\(suffix)") else { return }
        AlertManager.shared.serverUrl = clean
        setupOverlay.isHidden = true
        webView.load(URLRequest(url: url))
    }

    /// Desconecta de la caja actual y vuelve a mostrar la pantalla del código
    /// para conectar con otro local.
    private func resetBox() {
        prefs.removeObject(forKey: keyCode)
        prefs.removeObject(forKey: keyLastUrl)
        codeField.text = ""
        statusLabel.text = ""
        statusLabel.textColor = UIColor(white: 0.75, alpha: 1.0)
        connectButton.isEnabled = true
        AlertManager.shared.isEnabled = false
        AlertManager.shared.stopPolling()
        AlertManager.shared.serverUrl = ""
        AlertManager.shared.token = ""
        setupOverlay.isHidden = false
        webView.stopLoading()
        webView.load(URLRequest(url: URL(string: "about:blank")!))
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self = self, path.status == .satisfied else { return }
            DispatchQueue.main.async {
                let saved = self.prefs.string(forKey: self.keyCode) ?? ""
                if !saved.isEmpty && !self.setupOverlay.isHidden {
                    self.connectToBox(rawInput: saved)
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue.global(qos: .background))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        AlertManager.shared.pushStatusToWeb()
        // La app nativa toma la sesión de la página: así los avisos quedan
        // armados aunque la caja sirva la versión anterior de la página.
        AlertManager.shared.syncSessionFromWeb()
    }
}
