import Foundation

/// The session an iPhone has open, offered to a nearby Mac through Handoff. It travels as an
/// `NSUserActivity` whose type both apps declare in `NSUserActivityTypes`; the type differs per
/// build, like the `SessionLink` scheme, so a Debug phone hands off to the Debug Mac app.
public struct SessionHandoff: Equatable, Sendable {
    public let link: SessionLink
    /// For the Mac's message when the session runs on another host.
    public let title: String
    public let hostName: String?

    public init(link: SessionLink, title: String, hostName: String?) {
        self.link = link; self.title = title; self.hostName = hostName
    }

    /// The activity type this build declares first in its Info.plist's `NSUserActivityTypes`.
    public static func activityType(in bundle: Bundle = .main) -> String? {
        (bundle.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String])?.first
    }

    public func userInfo(scheme: String) -> [String: String] {
        var info = ["link": link.url(scheme: scheme).absoluteString, "title": title]
        if let hostName { info["hostName"] = hostName }
        return info
    }

    /// Accepts only a link `SessionLink` parses for this build's scheme.
    public init?(userInfo: [AnyHashable: Any]?, scheme: String) {
        guard let string = userInfo?["link"] as? String, let url = URL(string: string),
              let link = SessionLink(url: url, scheme: scheme) else { return nil }
        self.init(link: link, title: userInfo?["title"] as? String ?? "", hostName: userInfo?["hostName"] as? String)
    }
}
