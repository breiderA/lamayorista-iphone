import Foundation

/// Emparejamiento por internet con la caja de La Mayorista del Tenis.
/// Consulta el tema secreto en ntfy.sh a partir del código LMT-XXXX-XXXX-XXXX.
final class Rendezvous {
    static let defaultServer = "https://ntfy.sh"

    enum Status: Int {
        case online = 0
        case lanOnly = 1
        case offline = 2
        case noMessage = 3
        case unreachable = 4
        case error = 5
    }

    struct Lookup {
        var status: Status = .unreachable
        var url: String = ""
        var lan: [String] = []
        var ageMs: Int64 = 0
        var detail: String = ""

        var hasTarget: Bool {
            return status == .online || status == .lanOnly
        }
    }

    static func topicFromCode(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.isEmpty || value.hasPrefix("http://") || value.hasPrefix("https://") {
            return ""
        }
        if value.hasPrefix("lmt") {
            value = String(value.dropFirst(3))
        }
        let hex = value.unicodeScalars.filter { "0123456789abcdef".unicodeScalars.contains($0) }
        let clean = String(String.UnicodeScalarView(hex))
        guard clean.count >= 8 && clean.count <= 32 else { return "" }
        return "lmt-" + clean
    }

    static func lookup(code: String, server: String = defaultServer, completion: @escaping (Lookup) -> Void) {
        let topic = topicFromCode(code)
        guard !topic.isEmpty, let endpoint = URL(string: "\(server)/\(topic)/json?poll=1&since=24h") else {
            var res = Lookup()
            res.status = .error
            res.detail = "El código de emparejamiento no es válido."
            completion(res)
            return
        }

        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
        request.setValue("LMTMovil-iOS/3.5.4", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: request) { data, response, error in
            var result = Lookup()
            if let error = error {
                result.status = .unreachable
                result.detail = error.localizedDescription
                completion(result)
                return
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, let data = data,
                  let text = String(data: data, encoding: .utf8) else {
                result.status = .error
                result.detail = "El servicio de emparejamiento no respondió."
                completion(result)
                return
            }

            var bestTime: Int64 = -1
            var bestPayload: [String: Any]? = nil

            for line in text.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                guard let lineData = trimmed.data(using: .utf8),
                      let ev = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      (ev["event"] as? String) == "message",
                      let msgStr = ev["message"] as? String,
                      let msgData = msgStr.data(using: .utf8),
                      let payload = try? JSONSerialization.jsonObject(with: msgData) as? [String: Any],
                      (payload["app"] as? String) == "lmt" else {
                    continue
                }
                let t = (ev["time"] as? Int64) ?? 0
                if t >= bestTime {
                    bestTime = t
                    bestPayload = payload
                }
            }

            guard let payload = bestPayload else {
                result.status = .noMessage
                result.detail = "La caja aún no ha publicado su enlace."
                completion(result)
                return
            }

            let statusStr = (payload["status"] as? String) ?? ""
            let pubUrl = ((payload["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let lanArr = (payload["lan"] as? [String]) ?? []
            result.url = pubUrl
            result.lan = lanArr

            if statusStr == "offline" {
                result.status = .offline
                result.detail = "La caja avisó que se cerró."
            } else if !pubUrl.isEmpty {
                result.status = .online
            } else if !lanArr.isEmpty {
                result.status = .lanOnly
            } else {
                result.status = .noMessage
            }
            completion(result)
        }.resume()
    }
}
