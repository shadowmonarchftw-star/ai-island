import Foundation

/// Lightweight update check against GitHub Releases — no Sparkle, no keys.
/// Compares the running version with the repo's latest release tag; the
/// Settings window offers a one-click dmg download when newer.
final class UpdateChecker: ObservableObject {
    struct Available: Equatable {
        let version: String
        let url: URL
    }

    @Published private(set) var available: Available?

    static let repoAPI = URL(string: "https://api.github.com/repos/shadowmonarchftw-star/ai-island/releases/latest")!

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    func start() {
        check()
        Timer.scheduledTimer(withTimeInterval: 12 * 3600, repeats: true) { [weak self] _ in
            self?.check()
        }
    }

    func check() {
        var req = URLRequest(url: Self.repoAPI)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self, let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = obj["tag_name"] as? String else { return }
            let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard Self.isNewer(latest, than: self.currentVersion) else { return }
            // Prefer the dmg asset; fall back to the release page.
            var url = (obj["html_url"] as? String).flatMap(URL.init(string:))
            if let assets = obj["assets"] as? [[String: Any]],
               let dmg = assets.first(where: { ($0["name"] as? String)?.hasSuffix(".dmg") == true }),
               let dl = (dmg["browser_download_url"] as? String).flatMap(URL.init(string:)) {
                url = dl
            }
            guard let url else { return }
            DispatchQueue.main.async {
                self.available = Available(version: latest, url: url)
            }
        }.resume()
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
