import Foundation

/// Prueba en paralelo el enlace público (Cloudflare) y las direcciones LAN de la caja
/// verificando que /api/health responda {"ok":true}.
final class Connector {
    enum RouteKind: String {
        case cloudflare = "public"
        case lan = "lan"
        case direct = "direct"
    }

    struct ProbeResult {
        let baseUrl: String
        let kind: RouteKind
    }

    static func probeHealth(baseUrl: String, timeout: TimeInterval = 5.0, completion: @escaping (Bool) -> Void) {
        let clean = baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(clean)/api/health") else {
            completion(false)
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        URLSession.shared.dataTask(with: req) { data, response, _ in
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["ok"] as? Bool) == true else {
                completion(false)
                return
            }
            completion(true)
        }.resume()
    }

    static func selectBestRoute(publicUrl: String, lanUrls: [String], completion: @escaping (ProbeResult?) -> Void) {
        var candidates: [(String, RouteKind)] = []
        for lan in lanUrls where !lan.isEmpty {
            candidates.append((lan, .lan))
        }
        if !publicUrl.isEmpty {
            candidates.append((publicUrl, .cloudflare))
        }
        guard !candidates.isEmpty else {
            completion(nil)
            return
        }

        let lock = NSLock()
        var settled = false
        var remaining = candidates.count

        for (candidateUrl, kind) in candidates {
            probeHealth(baseUrl: candidateUrl, timeout: kind == .lan ? 2.8 : 6.5) { ok in
                lock.lock()
                defer { lock.unlock() }
                if settled { return }
                remaining -= 1
                if ok {
                    settled = true
                    completion(ProbeResult(baseUrl: candidateUrl, kind: kind))
                } else if remaining == 0 {
                    settled = true
                    completion(nil)
                }
            }
        }
    }
}
