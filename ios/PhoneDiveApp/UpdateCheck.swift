import SwiftUI

/// Finds out if TestFlight has a newer build. It sends nothing about the user or the iPhone.
@MainActor @Observable
final class UpdateCheck {
    static let testFlight = URL(string: "https://testflight.apple.com/join/A5Wsd5dq")!
    /// The newest build in the public beta. Change `docs/latest.json` after Apple approves a build.
    private static let latest = URL(string: "https://raw.githubusercontent.com/tamtom/phonedive/main/docs/latest.json")!
    private static let every: TimeInterval = 12 * 60 * 60

    private struct Latest: Decodable { let iosBuild: Int }
    enum Answer { case newer, none, failed }

    private(set) var newerBuild: Int?
    private let defaults = UserDefaults.standard

    static var currentBuild: Int { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? .max }
    static var currentVersion: String {
        "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(currentBuild))"
    }

    init() { show(defaults.integer(forKey: "update_latest_build")) }

    /// At most twice a day, or at once when the user asks.
    @discardableResult
    func check(asked: Bool = false) async -> Answer {
        if !asked, Date().timeIntervalSince1970 - defaults.double(forKey: "update_checked_at") < Self.every { return .none }
        let request = URLRequest(url: Self.latest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let latest = try? JSONDecoder().decode(Latest.self, from: data) else { return .failed }
        defaults.set(Date().timeIntervalSince1970, forKey: "update_checked_at")
        defaults.set(latest.iosBuild, forKey: "update_latest_build")
        if asked { defaults.removeObject(forKey: "update_later_build") }
        show(latest.iosBuild)
        return latest.iosBuild > Self.currentBuild ? .newer : .none
    }

    func later() {
        defaults.set(newerBuild, forKey: "update_later_build")
        newerBuild = nil
    }

    private func show(_ build: Int) {
        newerBuild = build > Self.currentBuild && build != defaults.integer(forKey: "update_later_build") ? build : nil
    }
}
