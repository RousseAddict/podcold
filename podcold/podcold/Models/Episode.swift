import Foundation

class Episode: NSObject {
    var guid: String = ""
    var title: String = ""
    var audioUrl: String = ""
    var pubDate: String = ""
    var duration: String = ""
    var summary: String = ""
    var artworkUrl: String = ""
    var podcastTitle: String = ""

    // MARK: - Identity
    //
    // <guid> is optional in RSS 2.0 and a fair number of feeds omit it. An empty
    // guid is not merely "missing" — it actively collides, because every key in
    // this class is derived from it: all guid-less episodes would share one
    // "pos_" key, one "dur_" key, one played-marker, one queue slot, and — worst
    // — one download path (Documents/.mp3, since the sanitiser maps "" to "").
    //
    // title+pubDate is preferred over audioUrl as the substitute: some feeds
    // append per-request tracking parameters to the enclosure URL, which would
    // make the identity change on every refresh and silently lose the saved
    // position each time.
    //
    // Episodes that already carry a real <guid> are untouched, so this does not
    // re-key any existing data.
    func ensureGuid() {
        guard guid.isEmpty else { return }
        if !title.isEmpty || !pubDate.isEmpty {
            guid = "\(title)|\(pubDate)"
        } else {
            guid = audioUrl
        }
    }

    func savedPosition() -> Double {
        return UserDefaults.standard.double(forKey: "pos_\(guid)")
    }
    func savePosition(_ seconds: Double) {
        UserDefaults.standard.set(seconds, forKey: "pos_\(guid)")
    }

    // MARK: - Progress
    //
    // A position inside the last few seconds of the file is a finished episode,
    // not a resume point. Storing it verbatim is what made an abandoned-at-99%
    // episode unplayable: the next play seeked to the end, the item reported
    // "played to end" immediately, and the player closed itself on open.
    //
    // The window scales with length — 15 s is most of a two-minute trailer — and
    // is capped so a three-hour show does not forfeit its last four minutes.
    static func finishWindow(for duration: Double) -> Double {
        guard duration > 0 else { return 0 }
        return min(15, duration * 0.02)
    }

    static func isFinished(position: Double, duration: Double) -> Bool {
        guard duration > 0 else { return false }
        return position >= duration - finishWindow(for: duration)
    }

    // Single funnel for every progress write — the periodic tick and the final
    // flush both go through here, so neither can store an end position.
    func recordProgress(_ seconds: Double, duration: Double) {
        saveDuration(duration)
        if Episode.isFinished(position: seconds, duration: duration) {
            savePosition(0)
            Episode.markPlayed(guid: guid)
        } else {
            savePosition(seconds)
        }
    }

    // Where playback should actually start: 0 when nothing worth resuming is
    // stored, or when the stored point is effectively the end of the file.
    func resumePosition() -> Double {
        let pos = savedPosition()
        guard pos > 5 else { return 0 }
        let total = totalDuration()
        return Episode.isFinished(position: pos, duration: total) ? 0 : pos
    }

    // MARK: - Duration
    // Feeds are inconsistent: itunes:duration may be plain seconds ("3600"),
    // "MM:SS" or "HH:MM:SS", and plenty of feeds omit it entirely. The real
    // length is only known once AVPlayer has loaded the asset, so it is cached
    // per guid the first time playback reports it.

    func savedDuration() -> Double {
        return UserDefaults.standard.double(forKey: "dur_\(guid)")
    }

    func saveDuration(_ seconds: Double) {
        // Written from the 1-s time observer — only touch UserDefaults on change
        guard seconds > 0, abs(savedDuration() - seconds) > 1 else { return }
        UserDefaults.standard.set(seconds, forKey: "dur_\(guid)")
    }

    // Best known total length in seconds; 0 when unknown.
    func totalDuration() -> Double {
        let cached = savedDuration()
        return cached > 0 ? cached : Episode.parseDuration(duration)
    }

    // Kept unoptimized: with -O the 5.6 compiler turns Double(String) into
    // Double(Substring), which the iOS 6 (Swift 5.1.5) runtime does not have.
    @_optimize(none)
    static func parseDuration(_ s: String) -> Double {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return 0 }
        var total: Double = 0
        for part in t.components(separatedBy: ":") {
            guard let v = Double(part) else { return 0 }
            total = total * 60 + v
        }
        return total
    }

    // MARK: - Played tracking
    // savedPosition() alone cannot distinguish "never started" from "marked done"
    // (both are 0), so completed episodes are tracked separately by guid.
    // Internal so BackupManager can export/import it by key.
    static let playedGuidsKey = "played_episode_guids"

    // The whole set from one read. Callers checking many episodes take it once per
    // pass: the old per-guid isPlayed() re-read and scanned the array — which only
    // ever grows — for every single lookup.
    static func playedGuids() -> Set<String> {
        return Set((UserDefaults.standard.stringArray(forKey: playedGuidsKey) ?? []).map(nativeString))
    }

    static func markPlayed(guid: String) {
        var set = playedGuids()
        set.insert(guid)
        UserDefaults.standard.set(Array(set), forKey: playedGuidsKey)
    }

    // Deliberately replaying a finished episode has to undo the marker, or it
    // stays filtered out of the New Episodes lane while it is playing.
    static func unmarkPlayed(guid: String) {
        var set = playedGuids()
        guard set.remove(guid) != nil else { return }
        UserDefaults.standard.set(Array(set), forKey: playedGuidsKey)
    }

    // MARK: - Publish date parsing (for sorting the "New Episodes" swim lane)
    private static let dateFormatters: [DateFormatter] = {
        ["EEE, dd MMM yyyy HH:mm:ss ZZZ",
         "EEE, dd MMM yyyy HH:mm:ss Z",
         "dd MMM yyyy HH:mm:ss ZZZ",
         "yyyy-MM-dd'T'HH:mm:ssZZZZZ",
         "yyyy-MM-dd'T'HH:mm:ssZ"].map { format in
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = format
            return f
        }
    }()

    func pubDateAsDate() -> Date? {
        guard !pubDate.isEmpty else { return nil }
        for f in Episode.dateFormatters {
            if let d = f.date(from: pubDate) { return d }
        }
        return nil
    }

    func localPath() -> String? {
        let path = localPathForWriting()
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }
    private static let docsDir = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first!
    private static let nonAlphanumerics = CharacterSet.alphanumerics.inverted

    func localPathForWriting() -> String {
        let safe = guid.components(separatedBy: Episode.nonAlphanumerics).joined(separator: "_")
        return (Episode.docsDir as NSString).appendingPathComponent("\(safe).mp3")
    }

    func fileSizeString() -> String {
        guard let path = localPath(),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let bytes = attrs[.size] as? Int else { return "" }
        let mb = Double(bytes) / 1_000_000
        return mb >= 1 ? String(format: "%.0f MB", mb) : String(format: "%.1f MB", mb)
    }

    func toDict() -> [String: Any] {
        return ["guid": guid, "title": title, "audioUrl": audioUrl,
                "pubDate": pubDate, "duration": duration, "summary": summary,
                "artworkUrl": artworkUrl, "podcastTitle": podcastTitle]
    }

    static func from(dict: [String: Any]) -> Episode {
        let e = Episode()
        e.guid         = nativeString(dict["guid"]         as? String ?? "")
        e.title        = nativeString(dict["title"]        as? String ?? "")
        e.audioUrl     = nativeString(dict["audioUrl"]     as? String ?? "")
        e.pubDate      = nativeString(dict["pubDate"]      as? String ?? "")
        e.duration     = nativeString(dict["duration"]     as? String ?? "")
        e.summary      = nativeString(dict["summary"]      as? String ?? "")
        e.artworkUrl   = nativeString(dict["artworkUrl"]   as? String ?? "")
        e.podcastTitle = nativeString(dict["podcastTitle"] as? String ?? "")
        // Records written before guid derivation existed can still carry "".
        // Deriving here keeps them consistent with what FeedParser now produces,
        // so a stored recent/download/queue entry matches the same episode when
        // it comes back from the feed.
        e.ensureGuid()
        return e
    }

    // MARK: - Recents

    // On disk rather than in UserDefaults, since each record carries the show notes
    // (see PlistStore). Internal so BackupManager can export/import it.
    static let recentsFile = PlistStore(key: "recent_episodes")

    static func loadRecents() -> [Episode] {
        guard let arr = recentsFile.read() as? [[String: Any]] else { return [] }
        return arr.map { Episode.from(dict: $0) }
    }

    static func saveRecents(_ episodes: [Episode]) {
        recentsFile.write(episodes.map { $0.toDict() })
    }

    // MARK: - Downloads

    static let downloadsFile = PlistStore(key: "downloaded_episodes")

    static func loadDownloads() -> [Episode] {
        guard let arr = downloadsFile.read() as? [[String: Any]] else { return [] }
        return arr.map { Episode.from(dict: $0) }.filter { $0.localPath() != nil }
    }

    static func addToDownloads(_ episode: Episode) {
        var list = loadAllDownloadRecords()
        list.removeAll { $0.guid == episode.guid }
        list.insert(episode, at: 0)
        downloadsFile.write(list.map { $0.toDict() })
    }

    static func removeFromDownloads(guid: String) {
        var list = loadAllDownloadRecords()
        list.removeAll { $0.guid == guid }
        downloadsFile.write(list.map { $0.toDict() })
    }

    // MARK: - Auto-delete finished downloads

    static let autoDeleteKey = "auto_delete_finished_downloads"

    // Off by default — bool(forKey:) returns false when unset.
    static var autoDeleteFinished: Bool {
        get { return UserDefaults.standard.bool(forKey: autoDeleteKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoDeleteKey) }
    }

    // Removes the downloaded file and its record. No-op if not downloaded.
    func deleteDownload() {
        if let path = localPath() {
            try? FileManager.default.removeItem(atPath: path)
        }
        Episode.removeFromDownloads(guid: guid)
    }

    func autoDeleteIfEnabled() {
        guard Episode.autoDeleteFinished else { return }
        deleteDownload()
    }

    // Raw load without file existence check (used internally)
    private static func loadAllDownloadRecords() -> [Episode] {
        guard let arr = downloadsFile.read() as? [[String: Any]] else { return [] }
        return arr.map { Episode.from(dict: $0) }
    }
}


// MARK: - Native strings

// Text read back from Foundation (plists, UserDefaults, NSArray files) arrives as
// lazily bridged NSStrings. On the Swift 5.1.5 runtime shipped for iOS 6, every hash,
// comparison or join of such a string takes the slow "foreign string" path. Measured
// on an iPhone 4S: hashing 150 feed URLs took 113 ms bridged and 0.6 ms native, and
// building 150 New Episodes card keys took 1.5 s. Converting once, where the models
// are decoded, makes everything downstream cheap. The text itself is unchanged.
func nativeString(_ s: String) -> String {
    // Native strings (and small ones) already have contiguous UTF-8: nothing to do.
    if s.utf8.withContiguousStorageIfAvailable({ _ in true }) != nil { return s }
    // Bridged: `as NSString` hands back the original object, and CFString converts it
    // in C. nil only for text that has no exact UTF-8 form; keep that as it was.
    if let data = (s as NSString).data(using: String.Encoding.utf8.rawValue) {
        return String(decoding: data, as: UTF8.self)
    }
    return s
}

// The same for a whole property-list value: dictionaries come back as [String: Any]
// and arrays as [Any], with every key and string native. Numbers, dates and data are
// returned as they are.
func nativePlistValue(_ value: Any) -> Any {
    if let s = value as? String { return nativeString(s) }
    if let dict = value as? NSDictionary {
        var out: [String: Any] = [:]
        for (key, item) in dict {
            guard let k = key as? String else { continue }
            out[nativeString(k)] = nativePlistValue(item)
        }
        return out
    }
    if let array = value as? NSArray { return array.map { nativePlistValue($0) } }
    return value
}
