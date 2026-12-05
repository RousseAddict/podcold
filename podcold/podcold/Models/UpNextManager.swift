import Foundation

// Builds the "New Episodes" swim lane on HomeVC: one card per subscribed podcast,
// showing its latest unplayed episode, sorted newest-first.
//
// Checking every subscription's feed on every app open would be slow, so:
//  - cachedUpNext() reads only from LatestEpisodeCache (instant, no network)
//  - refreshStale() re-checks feeds not verified in the last 45 min, ONE AT A TIME
//    (chained, not parallel — avoids spawning a thread per subscription on iPhone 4S,
//    same rule as the static-queue convention used elsewhere in this app)
class UpNextManager {
    static let shared = UpNextManager()
    private init() {}

    // How far back into a feed the lane is willing to look. Tapping Done marks an episode
    // played and drops its cache entry, so the next refresh walks one step further back —
    // unbounded, that keeps offering older episodes until the whole feed history is used
    // up. With a window of 2, a podcast with 3 unplayed episodes goes quiet after two
    // Dones and only speaks up again when a genuinely new episode slides into the window.
    static let maxNewEpisodesKey = "max_new_episodes"
    static let maxNewEpisodesRange = 1...10
    private static let maxNewEpisodesDefault = 3

    static var maxNewEpisodes: Int {
        // integer(forKey:) returns 0 when unset, which is indistinguishable from a real
        // 0 — but 0 is outside the allowed range, so it can only mean "never set".
        get {
            let v = UserDefaults.standard.integer(forKey: maxNewEpisodesKey)
            return maxNewEpisodesRange.contains(v) ? v : maxNewEpisodesDefault
        }
        set { UserDefaults.standard.set(newValue, forKey: maxNewEpisodesKey) }
    }

    private var refreshing = false
    // Counted, not a bool: overlapping user-facing requests are normal — EpisodeListVC
    // can have its initial load() and a loadMore() re-fetch outstanding at once — and a
    // bool let the first completion un-pause the batch while the second request was
    // still waiting its turn on the serial feed lane.
    private var suspendCount = 0
    private var paused: Bool { return suspendCount > 0 }
    private var pending: [Podcast] = []
    private var inProgressGuids: Set<String> = []

    // This batch owns CurlFetcher's serial feed lane for as long as it runs, so a
    // screen the user is actually looking at would queue behind every remaining
    // subscription. Yielding between feeds bounds that wait to the one download
    // already in flight instead of all of them.
    func suspend() { suspendCount += 1 }

    func resume() {
        guard suspendCount > 0 else { return }
        suspendCount -= 1
        if suspendCount == 0 && !refreshing { processNext() }
    }

    // Called after each feed in the batch resolves, so HomeVC can incrementally re-render.
    var onUpdate: (() -> Void)?

    // Drives HomeVC's "New Episodes" sync tag. True from the moment a batch is
    // queued until its last feed resolves — including while suspend() has the batch
    // parked, since the remaining feeds are still coming.
    var isSyncing: Bool { return refreshing || !pending.isEmpty }
    // Fires when a batch starts, moves on to its next feed, and finishes.
    var onSyncStateChange: (() -> Void)?

    // The "3/12" in the sync tag: the feed currently in flight, out of the whole batch.
    private var syncTotal = 0
    var syncProgress: (current: Int, total: Int) { return (syncTotal - pending.count, syncTotal) }

    func cachedUpNext(podcasts: [Podcast], inProgressGuids: Set<String>) -> [(Podcast, Episode)] {
        // One read of each store for the whole pass, not one per subscription.
        let cache = LatestEpisodeCache.snapshot()
        let played = Episode.playedGuids()
        var results: [(published: Date, podcast: Podcast, episode: Episode)] = []
        for podcast in podcasts {
            guard let ep = cache.episode(feedUrl: podcast.feedUrl) else { continue }
            guard !inProgressGuids.contains(ep.guid), !played.contains(ep.guid) else { continue }
            results.append((cache.published(feedUrl: podcast.feedUrl, episode: ep), podcast, ep))
        }
        // Keys come from the loop above. Parsing inside the comparator ran the date
        // formatters twice per comparison — a hundred-odd parses for 15 cards, on the
        // main thread, during the pop animation.
        return results.sorted { $0.published > $1.published }.map { ($0.podcast, $0.episode) }
    }

    func refreshStale(podcasts: [Podcast], inProgressGuids: Set<String>) {
        guard !refreshing else { return }
        // A batch parked by suspend() is the same batch picking back up: the feeds it
        // already checked are fresh now and drop out of the stale list, so carry them
        // in the count rather than restarting the tag at 1.
        let done = pending.isEmpty ? 0 : syncTotal - pending.count
        self.inProgressGuids = inProgressGuids
        let cache = LatestEpisodeCache.snapshot()
        pending = podcasts.filter { cache.isStale(feedUrl: $0.feedUrl) }
        syncTotal = done + pending.count
        onSyncStateChange?()
        processNext()
    }

    private func processNext() {
        guard !pending.isEmpty else { refreshing = false; onSyncStateChange?(); return }
        // Yield the feed lane; resume() picks the batch back up where it stopped.
        guard !paused else { refreshing = false; return }
        refreshing = true
        let podcast = pending.removeFirst()
        onSyncStateChange?()
        // A 304 only helps with the parsed page to pick from, and Caches can be purged
        // — without it, send no validators and get the page.
        let validators = EpisodeListCache.exists(feedUrl: podcast.feedUrl)
            ? LatestEpisodeCache.snapshot().validators(feedUrl: podcast.feedUrl)
            : FeedValidators()
        FeedParser.parseIfChanged(feedUrl: podcast.feedUrl, podcastTitle: podcast.title,
                                  validators: validators) { [weak self] check in
            guard let self = self else { return }
            switch check {
            case .episodes(let parsed, let received):
                // This batch already paid for the download and the parse, so hand the
                // full list to EpisodeListCache too — opening the podcast afterwards is
                // then free.
                EpisodeListCache.store(feedUrl: podcast.feedUrl, episodes: parsed)
                self.finish(podcast, episodes: parsed, validators: received)
            case .unchanged:
                // Nothing new on the server — pick again from the page cached last time,
                // since the played set or the window may have moved since. Read off the
                // main thread; `refreshing` stays true meanwhile, so neither resume()
                // nor refreshStale() can start another feed before this one finishes.
                EpisodeListCache.cachedInBackground(feedUrl: podcast.feedUrl) { [weak self] cached in
                    self?.finish(podcast, episodes: cached, validators: validators)
                }
            case .failed:
                self.finish(podcast, episodes: [], validators: validators)
            }
        }
    }

    // Records one feed's result and moves the batch on. Main thread.
    private func finish(_ podcast: Podcast, episodes: [Episode], validators kept: FeedValidators) {
        // Empty means the fetch failed — offline, timed out, or a captive portal's
        // HTML page — not that the podcast has nothing new. Keep the card.
        guard !episodes.isEmpty else {
            LatestEpisodeCache.deferRetry(feedUrl: podcast.feedUrl)
            processNext()
            return
        }
        // Feed order is newest-first, so the window is simply the head of the list.
        let played = Episode.playedGuids()
        let qualifying = episodes.prefix(UpNextManager.maxNewEpisodes).first {
            !self.inProgressGuids.contains($0.guid) && !played.contains($0.guid)
        }
        LatestEpisodeCache.store(feedUrl: podcast.feedUrl, episode: qualifying, validators: kept)
        onUpdate?()
        processNext()
    }
}
