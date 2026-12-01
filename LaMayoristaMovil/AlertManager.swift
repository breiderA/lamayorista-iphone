import Foundation
import UserNotifications
import AVFoundation
import WebKit
import BackgroundTasks

/// Servicio nativo de notificaciones y voz en español para iPhone.
/// Expone window.LmtNative dentro del WKWebView para compatibilidad total con MobileApp.tsx.
///
/// POR QUÉ EL AVISO NO LLEGABA EN SEGUNDO PLANO: cuando la app queda tapada, iOS
/// la congela y el Timer de 4 segundos deja de latir. Por eso el aviso sonaba
/// solo al abrir la app. Ahora el mismo aviso llega por tres caminos:
///   1. Timer de 4 s con la app abierta (respuesta inmediata).
///   2. BGAppRefreshTask: iOS despierta la app dormida aunque esté congelada.
///   3. Revisión inmediata al entrar en segundo plano (los segundos que da iOS).
/// Los avisos ya mostrados quedan guardados en disco, así que iOS puede
/// despertar la app las veces que quiera sin repetir el mismo aviso.
final class AlertManager: NSObject, WKScriptMessageHandler {
    static let shared = AlertManager()

    /// Identificador de la tarea de fondo. Tiene que ser exactamente el mismo
    /// que aparece en BGTaskSchedulerPermittedIdentifiers del Info.plist.
    static let refreshTaskIdentifier = "com.lamayoristadeltenis.movil.refresh"

    private let defaults = UserDefaults.standard
    private var pollTimer: Timer?
    private var audioPlayer: AVAudioPlayer?
    private let checkLock = NSLock()
    private var checking = false
    weak var webView: WKWebView?

    /// Cuando el usuario pide «cambiar de caja», MainViewController muestra la
    /// pantalla del código para conectar con el otro local.
    var onChangeBox: (() -> Void)?

    /// Cierra la tarea de fondo una sola vez: si el trabajo termina y además
    /// se dispara la caducidad, iOS se queja de dos cierres.
    private final class Gate {
        private let lock = NSLock()
        private var closed = false
        func run(_ action: () -> Void) {
            lock.lock()
            if closed {
                lock.unlock()
                return
            }
            closed = true
            lock.unlock()
            action()
        }
    }

    var isEnabled: Bool {
        get { defaults.bool(forKey: "lmt_alerts_enabled") }
        set { defaults.set(newValue, forKey: "lmt_alerts_enabled") }
    }

    var serverUrl: String {
        get { defaults.string(forKey: "lmt_alerts_url") ?? "" }
        set { defaults.set(newValue, forKey: "lmt_alerts_url") }
    }

    var token: String {
        get { defaults.string(forKey: "lmt_alerts_token") ?? "" }
        set { defaults.set(newValue, forKey: "lmt_alerts_token") }
    }

    var role: String {
        get { defaults.string(forKey: "lmt_alerts_role") ?? "admin" }
        set { defaults.set(newValue, forKey: "lmt_alerts_role") }
    }

    /// Nombre del usuario: sirve para saber qué pagos y devoluciones son suyos.
    var displayName: String {
        get { defaults.string(forKey: "lmt_alerts_name") ?? "" }
        set { defaults.set(newValue, forKey: "lmt_alerts_name") }
    }

    /// Cuando el usuario apaga los avisos a propósito, no se vuelven a armar
    /// solos en el próximo ingreso.
    var explicitlyDisabled: Bool {
        get { defaults.bool(forKey: "lmt_alerts_disabled") }
        set { defaults.set(newValue, forKey: "lmt_alerts_disabled") }
    }

    /// Estado ya avisado, guardado en disco (clave "ap:APR-0001", "de:SOL-0001").
    /// Gracias a esto la app no repite el aviso cuando iOS la reinicia en
    /// segundo plano ni cuando vuelve de la carpeta.
    private var seenState: [String: String] {
        get { defaults.dictionary(forKey: "lmt_alert_state") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "lmt_alert_state") }
    }

    /// Ya se hizo la primera pasada: a partir de ahí, lo que aparezca nuevo
    /// en la caja sí se avisa.
    private var isSeeded: Bool {
        get { defaults.bool(forKey: "lmt_alert_seeded") }
        set { defaults.set(newValue, forKey: "lmt_alert_seeded") }
    }

    func requestPermission(completion: ((Bool) -> Void)? = nil) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                self.pushStatusToWeb()
                completion?(granted)
            }
        }
    }

    func startPollingIfNeeded() {
        stopPolling()
        guard isEnabled, !serverUrl.isEmpty, !token.isEmpty else { return }
        let start = { [weak self] in
            guard let self = self else { return }
            self.pollTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
                self?.checkPending()
            }
            self.checkPending()
        }
        // El Timer necesita el hilo principal: si ya estamos en él, arranca de
        // una vez para que el estado "activo" sea cierto de inmediato.
        if Thread.isMainThread {
            start()
        } else {
            DispatchQueue.main.async(execute: start)
        }
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Revisa la caja y avisa lo que sea nuevo. La usan el timer de la app
    /// abierta, la tarea de fondo de iOS y la revisión al entrar en segundo plano.
    func checkPending(completion: ((Bool) -> Void)? = nil) {
        guard isEnabled, !serverUrl.isEmpty, !token.isEmpty,
              let url = URL(string: "\(serverUrl)/api/bootstrap") else {
            completion?(false)
            return
        }
        guard beginCheck() else {
            completion?(false)
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        URLSession.shared.dataTask(with: req) { [weak self] data, response, _ in
            guard let self = self else { return }
            self.endCheck()
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let data = data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let db = root["db"] as? [String: Any] else {
                completion?(false)
                return
            }
            self.evaluate(db: db)
            completion?(true)
        }.resume()
    }

    private func beginCheck() -> Bool {
        checkLock.lock()
        defer { checkLock.unlock() }
        if checking { return false }
        checking = true
        return true
    }

    private func endCheck() {
        checkLock.lock()
        checking = false
        checkLock.unlock()
    }

    /// Compara lo que trae la caja con lo ya avisado y dispara los avisos nuevos.
    /// Al jefe le avisa lo que espera su confirmación; al trabajador, lo que el
    /// jefe YA decidió de lo suyo (aprobado o rechazado).
    private func evaluate(db: [String: Any]) {
        var state = seenState
        var changed = false
        let me = displayName
        let isAdmin = role == "admin"
        // La primera pasada solo deja anotado lo que hay: así la app no avisa
        // de golpe por todo lo viejo cuando se instala o entra en sesión.
        let firstRun = !isSeeded

        let approvals = db["approvals"] as? [[String: Any]] ?? []
        for item in approvals {
            guard let code = item["code"] as? String,
                  let status = item["status"] as? String else { continue }
            let key = "ap:\(code)"
            let previous = storedStatus(state[key])
            let worker = (item["workerName"] as? String) ?? "Trabajador"

            if !firstRun {
                if isAdmin {
                    if status == "pending" && previous != "pending" {
                        let amount = money(item["amount"])
                        let method = ((item["paymentMethod"] as? String) == "transfer") ? "Transferencia" : "Tarjeta"
                        fireNotification(
                            title: "Pago por confirmar · \(code)",
                            body: "\(worker) · \(method) · $\(amount). Toca para revisar.",
                            voiceFile: "venta_por_confirmar",
                            route: "approvals"
                        )
                    }
                } else if worker == me, status != "pending", previous != status {
                    if status == "approved" {
                        fireNotification(
                            title: "Pago aprobado",
                            body: "\(code) · $\(money(item["amount"])). La venta quedó registrada.",
                            voiceFile: "pago_aprobado",
                            route: "home"
                        )
                    } else if status == "rejected" {
                        let reason = (item["rejectReason"] as? String) ?? "Revisa la solicitud con el jefe."
                        fireNotification(
                            title: "Pago rechazado",
                            body: "\(code) · \(reason)",
                            voiceFile: "pago_rechazado",
                            route: "home"
                        )
                    }
                }
            }

            if previous != status {
                state[key] = "\(status)|\(Int(Date().timeIntervalSince1970))"
                changed = true
            }
        }

        let requests = db["returnRequests"] as? [[String: Any]] ?? []
        for item in requests {
            guard let code = item["code"] as? String,
                  let status = item["status"] as? String else { continue }
            let key = "de:\(code)"
            let previous = storedStatus(state[key])
            let worker = (item["workerName"] as? String) ?? "Trabajador"

            if !firstRun {
                if isAdmin {
                    if status == "pending" && previous != "pending" {
                        fireNotification(
                            title: "Devolución por revisar · \(code)",
                            body: "\(worker) · $\(money(item["total"])). Toca para revisarla.",
                            voiceFile: "venta_por_confirmar",
                            route: "returns"
                        )
                    }
                } else if worker == me, status != "pending", previous != status {
                    if status == "approved" {
                        fireNotification(
                            title: "Devolución aprobada",
                            body: "\(code) · $\(money(item["total"])). Ya quedó registrada.",
                            voiceFile: "pago_aprobado",
                            route: "returns"
                        )
                    } else if status == "rejected" {
                        let reason = (item["rejectReason"] as? String) ?? "El jefe no la aprobó."
                        fireNotification(
                            title: "Devolución rechazada",
                            body: "\(code) · \(reason)",
                            voiceFile: "pago_rechazado",
                            route: "returns"
                        )
                    }
                }
            }

            if previous != status {
                state[key] = "\(status)|\(Int(Date().timeIntervalSince1970))"
                changed = true
            }
        }

        if changed {
            seenState = prune(state)
        }
        if firstRun {
            isSeeded = true
        }
    }

    /// Estado guardado de un aviso: "aprobado|1712345678" se lee "aprobado".
    private func storedStatus(_ stored: String?) -> String {
        guard let stored = stored else { return "" }
        return stored.split(separator: "|").first.map(String.init) ?? ""
    }

    /// Convierte el monto que llega de la caja (número o texto) en texto simple.
    private func money(_ value: Any?) -> String {
        if let intValue = value as? Int { return String(intValue) }
        if let doubleValue = value as? Double { return String(format: "%.0f", doubleValue) }
        if let stringValue = value as? String { return stringValue }
        return "0"
    }

    /// La caja guarda todo para siempre: aquí solo se conservan los últimos 150
    /// avisos para que el archivo no crezca sin control.
    private func prune(_ state: [String: String]) -> [String: String] {
        guard state.count > 150 else { return state }
        let sorted = state.sorted { stamp($0.value) < stamp($1.value) }
        return Dictionary(uniqueKeysWithValues: sorted.suffix(150).map { ($0.key, $0.value) })
    }

    private func stamp(_ value: String) -> Int {
        let parts = value.split(separator: "|")
        guard parts.count > 1 else { return 0 }
        return Int(parts[1]) ?? 0
    }

    func fireNotification(title: String, body: String, voiceFile: String, route: String = "") {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = UNNotificationSound(named: UNNotificationSoundName("\(voiceFile).wav"))
        content.userInfo = ["lmt_route": route]

        // Sin disparador: el sistema entrega el aviso aunque la app esté
        // dormida o congelada en segundo plano.
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
        playVoice(named: voiceFile)
    }

    /// Cuando el jefe toca el aviso, la app abre en la pantalla que corresponde.
    func openRoute(_ route: String) {
        let safe = route.replacingOccurrences(of: "'", with: "")
        DispatchQueue.main.async {
            self.webView?.evaluateJavaScript(
                "window.dispatchEvent(new CustomEvent('lmt-route', { detail: { route: '\(safe)' } }));",
                completionHandler: nil
            )
        }
    }

    /// La app nativa lee la sesión de la página (caja, token, rol y nombre) con
    /// JavaScript. Así el aviso se arma solo, aunque la caja todavía esté
    /// sirviendo la versión anterior de la página móvil.
    func syncSessionFromWeb() {
        guard let webView = webView else { return }
        let script = """
        (function () {
          try {
            var raw = localStorage.getItem('lmt_offline_session_v1') || '';
            var role = '';
            var name = '';
            if (raw) {
              var data = JSON.parse(raw);
              role = data.role || '';
              name = data.displayName || '';
            }
            return JSON.stringify({
              url: window.location.origin,
              token: localStorage.getItem('lmt_mobile_token') || '',
              role: role,
              name: name
            });
          } catch (e) {
            return '';
          }
        })()
        """
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            guard let self = self,
                  let raw = result as? String,
                  let data = raw.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data),
                  let object = parsed as? [String: Any],
                  let token = object["token"] as? String,
                  !token.isEmpty else { return }
            self.adoptSession(
                url: (object["url"] as? String) ?? self.serverUrl,
                token: token,
                role: (object["role"] as? String) ?? "",
                name: (object["name"] as? String) ?? ""
            )
        }
    }

    /// Guarda la sesión y arma los avisos (salvo que el usuario los haya
    /// apagado a propósito).
    func adoptSession(url: String, token: String, role: String, name: String) {
        if !url.isEmpty { serverUrl = url }
        if !token.isEmpty { self.token = token }
        if !role.isEmpty { self.role = role }
        if !name.isEmpty { displayName = name }
        guard !explicitlyDisabled else { return }
        requestPermission { granted in
            if granted {
                self.isEnabled = true
                self.startPollingIfNeeded()
                self.scheduleBackgroundRefresh()
                self.pushStatusToWeb()
            }
        }
    }

    /// Programa el refresco de fondo: iOS elige el momento, pero siempre
    /// despierta la app aunque esté congelada en segundo plano.
    func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // iOS a veces ya tiene una tarea igual programada: no es problema.
        }
    }

    func cancelBackgroundRefresh() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTaskIdentifier)
    }

    /// Tarea de fondo: iOS despertó la app dormida. Se revisa la caja, se avisa
    /// lo nuevo y se programa la siguiente vuelta.
    func handleBackgroundRefresh(task: BGTask) {
        scheduleBackgroundRefresh()
        let gate = Gate()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else {
                gate.run { task.setTaskCompleted(success: false) }
                return
            }
            self.checkPending { ok in
                gate.run { task.setTaskCompleted(success: ok) }
            }
        }
        task.expirationHandler = {
            work.cancel()
            gate.run { task.setTaskCompleted(success: false) }
        }
        DispatchQueue.global(qos: .utility).async(execute: work)
    }

    /// La app se va a segundo plano: iOS concede unos segundos, se revisa una
    /// vez más y se programa el refresco de fondo.
    func applicationDidEnterBackground() {
        syncSessionFromWeb()
        scheduleBackgroundRefresh()
        checkPending()
    }

    /// La app vuelve a verse: se reinicia el timer y se revisa de inmediato.
    func applicationWillEnterForeground() {
        syncSessionFromWeb()
        startPollingIfNeeded()
        checkPending()
    }

    func playVoice(named name: String) {
        guard let url = Bundle.main.url(forResource: name, withExtension: "wav") else { return }
        DispatchQueue.main.async {
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
                try AVAudioSession.sharedInstance().setActive(true)
                self.audioPlayer = try AVAudioPlayer(contentsOf: url)
                self.audioPlayer?.play()
            } catch {
                // ignore audio failure
            }
        }
    }

    func statusJsonString(permissionGranted: Bool = true) -> String {
        let dict: [String: Any] = [
            "native": true,
            "enabled": isEnabled,
            "permission": permissionGranted,
            "running": isEnabled && pollTimer != nil,
            "batteryOptimized": false,
            "mode": isEnabled ? "native" : "off"
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"native\":true,\"enabled\":false}"
        }
        return str
    }

    func pushStatusToWeb() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let granted = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            let json = self.statusJsonString(permissionGranted: granted)
            DispatchQueue.main.async {
                self.webView?.evaluateJavaScript(
                    "window.__lmtNativeStatus = \(json); if(window.LmtAlerts && window.LmtAlerts.onAlertsChanged){ window.LmtAlerts.onAlertsChanged(\(json)); }",
                    completionHandler: nil
                )
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        switch action {
        case "enableAlerts":
            serverUrl = (body["url"] as? String) ?? serverUrl
            token = (body["token"] as? String) ?? token
            role = (body["role"] as? String) ?? role
            displayName = (body["name"] as? String) ?? displayName
            explicitlyDisabled = false
            isEnabled = true
            requestPermission { granted in
                if granted {
                    self.startPollingIfNeeded()
                    self.scheduleBackgroundRefresh()
                }
                self.pushStatusToWeb()
            }
        case "updateSession":
            // La web acaba de iniciar sesión: la capa nativa se guarda los
            // datos para poder avisar aunque la app quede dormida. Así el
            // aviso llega en segundo plano sin que el jefe toque nada.
            adoptSession(
                url: (body["url"] as? String) ?? serverUrl,
                token: (body["token"] as? String) ?? token,
                role: (body["role"] as? String) ?? role,
                name: (body["name"] as? String) ?? displayName
            )
            pushStatusToWeb()
        case "disableAlerts":
            explicitlyDisabled = true
            isEnabled = false
            stopPolling()
            cancelBackgroundRefresh()
            pushStatusToWeb()
        case "endSession":
            // Salió de la sesión: se borran los datos de acceso, pero el
            // celular queda listo para avisar en el próximo ingreso.
            token = ""
            serverUrl = ""
            displayName = ""
            isEnabled = false
            stopPolling()
            cancelBackgroundRefresh()
            pushStatusToWeb()
        case "testAlert":
            fireNotification(
                title: "Aviso de prueba · La Mayorista",
                body: "Las notificaciones y la voz en español están activas en tu iPhone.",
                voiceFile: "venta_por_confirmar"
            )
            pushStatusToWeb()
        case "requestPermission":
            requestPermission()
        case "changeBox":
            // Desconecta de la caja actual y muestra la pantalla del código.
            DispatchQueue.main.async {
                self.onChangeBox?()
            }
        default:
            pushStatusToWeb()
        }
    }

    static var bridgeUserScript: WKUserScript {
        let js = """
        window.__lmtNativeStatus = { native: true, enabled: true, permission: true, running: true, batteryOptimized: false, mode: 'native' };
        window.LmtNative = {
          getAlertStatus: function() { return JSON.stringify(window.__lmtNativeStatus); },
          enableAlerts: function(url, token, role, name) {
            window.__lmtNativeStatus.enabled = true;
            window.__lmtNativeStatus.running = true;
            window.webkit.messageHandlers.lmtBridge.postMessage({ action: 'enableAlerts', url: url, token: token, role: role, name: name });
            return JSON.stringify(window.__lmtNativeStatus);
          },
          updateSession: function(url, token, role, name) {
            window.webkit.messageHandlers.lmtBridge.postMessage({ action: 'updateSession', url: url, token: token, role: role, name: name });
            return JSON.stringify(window.__lmtNativeStatus);
          },
          endSession: function() {
            window.webkit.messageHandlers.lmtBridge.postMessage({ action: 'endSession' });
            return JSON.stringify(window.__lmtNativeStatus);
          },
          disableAlerts: function() {
            window.__lmtNativeStatus.enabled = false;
            window.__lmtNativeStatus.running = false;
            window.webkit.messageHandlers.lmtBridge.postMessage({ action: 'disableAlerts' });
            return JSON.stringify(window.__lmtNativeStatus);
          },
          testAlert: function() {
            window.webkit.messageHandlers.lmtBridge.postMessage({ action: 'testAlert' });
            return JSON.stringify(window.__lmtNativeStatus);
          },
          requestNotificationPermission: function() {
            window.webkit.messageHandlers.lmtBridge.postMessage({ action: 'requestPermission' });
          },
          openNotificationSettings: function() {},
          openBatterySettings: function() {},
          changeBox: function() {
            window.webkit.messageHandlers.lmtBridge.postMessage({ action: 'changeBox' });
          }
        };
        """
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }
}
