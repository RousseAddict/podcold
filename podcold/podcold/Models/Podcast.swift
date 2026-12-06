import Foundation

class Podcast: NSObject {
    var collectionId: Int = 0
    var title: String = ""
    var author: String = ""
    var feedUrl: String = ""
    var artworkUrl: String = ""
    var artworkUrl600: String = ""
    var genre: String = ""
    var episodeCount: Int = 0

    static let subscriptionsKey = "subscribed_podcasts"

    // Runs on every visit to Home. Casting the stored array to [[String: Any]] and
    // reading bridged strings cost ~340 ms for 150 subscriptions on a 4S; converting
    // each entry to native first (nativePlistValue) makes it a few ms. Like the old
    // cast, one entry that is not a dictionary means no subscriptions at all.
    static func loadSubscriptions() -> [Podcast] {
        guard let arr = UserDefaults.standard.array(forKey: subscriptionsKey) else { return [] }
        var podcasts: [Podcast] = []
        podcasts.reserveCapacity(arr.count)
        for item in arr {
            guard let dict = nativePlistValue(item) as? [String: Any] else { return [] }
            podcasts.append(Podcast.from(dict: dict))
        }
        return podcasts
    }

    static func saveSubscriptions(_ podcasts: [Podcast]) {
        UserDefaults.standard.set(podcasts.map { $0.toDict() }, forKey: subscriptionsKey)
    }

    static func isSubscribed(feedUrl: String) -> Bool {
        guard let arr = UserDefaults.standard.array(forKey: subscriptionsKey) as? [[String: Any]] else { return false }
        return arr.contains { ($0["feedUrl"] as? String) == feedUrl }
    }

    func toDict() -> [String: Any] {
        return ["collectionId": collectionId, "title": title, "author": author,
                "feedUrl": feedUrl, "artworkUrl": artworkUrl, "artworkUrl600": artworkUrl600, "genre": genre]
    }

    static func from(dict: [String: Any]) -> Podcast {
        let p = Podcast()
        p.collectionId = dict["collectionId"] as? Int ?? 0
        p.title        = nativeString(dict["title"]        as? String ?? "")
        p.author       = nativeString(dict["author"]       as? String ?? "")
        p.feedUrl      = nativeString(dict["feedUrl"]      as? String ?? "")
        p.artworkUrl   = nativeString(dict["artworkUrl"]   as? String ?? "")
        p.artworkUrl600 = nativeString(dict["artworkUrl600"] as? String ?? "")
        p.genre        = nativeString(dict["genre"]        as? String ?? "")
        return p
    }
}
