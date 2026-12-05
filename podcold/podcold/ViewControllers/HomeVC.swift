import UIKit

class HomeVC: UIViewController, UIScrollViewDelegate {
    private var scrollView: UIScrollView!
    // Each section is built into its own container, so a change to one rebuilds only
    // that one, and stacking them is three frame assignments. A New Episodes result
    // used to tear down and recreate the whole screen, grid included.
    private let continueSection    = UIView()
    private let newEpisodesSection = UIView()
    private let podcastsSection    = UIView()
    private var podcasts:       [Podcast] = []
    private var recentEpisodes: [Episode] = []
    private var upNext:         [(Podcast, Episode)] = []
    private var didBuild = false
    private var builtPodcastUrls: [String] = []
    private var builtRecentState: [String] = []
    private var builtUpNextGuids: [String] = []
    private var inProgressGuids: Set<String> = []
    private var rebuildScheduled = false
    private var builtSyncing = false
    private weak var newEpisodesHeader: UILabel?
    private weak var newEpisodesStrip: CardStrip?
    private weak var syncTag: UIView?
    private weak var syncCountLabel: UILabel?
    // Grid covers not requested yet. Each waits until its cell comes within a screen
    // of the visible area (loadNearbyGridArt). Requesting all of them up front queued
    // ~150 mostly off-screen covers for a large library, on the serial decode queue
    // and image lane, ahead of the thumbnails in the strips.
    private var pendingGridArt: [(view: AsyncImageView, url: String)] = []

    deinit {
        NotificationCenter.default.removeObserver(self)
        // UIScrollView's delegate is assign, not weak, before iOS 9.
        scrollView?.delegate = nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "podcold"
        view.backgroundColor = UIColor(red: 0.1, green: 0.1, blue: 0.14, alpha: 1)
        // Phosphor icons throughout (magnifying-glass, gear, download-simple), so the bar
        // matches. Image-only items have no title, so VoiceOver needs the label instead.
        let searchBtn   = UIBarButtonItem(image: UIImage(named: "search-icon"), style: .plain, target: self, action: #selector(openSearch))
        searchBtn.accessibilityLabel = "Search"
        let settingsBtn = UIBarButtonItem(image: UIImage(named: "gear-icon"), style: .plain, target: self, action: #selector(openSettings))
        navigationItem.rightBarButtonItems = [searchBtn, settingsBtn]
        let downloadsBtn = UIBarButtonItem(image: UIImage(named: "downloads-icon"), style: .plain, target: self, action: #selector(openDownloads))
        downloadsBtn.accessibilityLabel = "Downloads"
        navigationItem.leftBarButtonItem = downloadsBtn
        scrollView = UIScrollView(frame: view.bounds)
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        view.addSubview(scrollView)
        for section in [continueSection, newEpisodesSection, podcastsSection] {
            scrollView.addSubview(section)
        }
        // Coming back from the background with Home already on screen runs neither
        // viewWillAppear nor viewDidAppear, so New Episodes stayed exactly as stale as
        // it was when the app was left.
        NotificationCenter.default.addObserver(self, selector: #selector(appWillEnterForeground),
                                               name: UIApplication.willEnterForegroundNotification,
                                               object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadState()
    }

    @objc private func appWillEnterForeground() {
        // Only while Home is the screen showing — otherwise the trip back to it runs
        // viewWillAppear and viewDidAppear, which do the same.
        guard isViewLoaded, view.window != nil else { return }
        reloadState()
        applyState()
    }

    private func reloadState() {
        podcasts       = Podcast.loadSubscriptions()
        recentEpisodes = Episode.loadRecents().filter { $0.savedPosition() > 30 }

        inProgressGuids = Set(recentEpisodes.map { $0.guid })
        upNext = UpNextManager.shared.cachedUpNext(podcasts: podcasts, inProgressGuids: inProgressGuids)
        UpNextManager.shared.onUpdate = { [weak self] in self?.scheduleUpNextRebuild() }
        // Bound after refreshStale: that call flips the state synchronously, and the
        // sync tag is already accounted for by the applyState() pass that follows.
        UpNextManager.shared.refreshStale(podcasts: podcasts, inProgressGuids: inProgressGuids)
        UpNextManager.shared.onSyncStateChange = { [weak self] in self?.updateSyncIndicator() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // The refresh batch keeps running while the user is on another screen; its
        // results still land in LatestEpisodeCache, and viewDidAppear's dirty check
        // picks them up on return. Rebuilding an off-screen hierarchy is pure waste.
        UpNextManager.shared.onUpdate = nil
        UpNextManager.shared.onSyncStateChange = nil
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        applyState()
    }

    // Rebuilds only the sections whose content changed since they were last built —
    // coming back from the player usually moves Continue Listening and nothing else.
    private func applyState() {
        let newUrls   = podcasts.map { $0.feedUrl }
        let newState  = recentFingerprint()
        let newUpNext = upNext.map { $0.1.guid }
        // The first pass builds everything. With no subscriptions every list equals its
        // empty "built" value, so a fresh install used to show a blank screen instead
        // of the empty state.
        let first = !didBuild
        didBuild = true
        var changed = false
        if first || newUrls != builtPodcastUrls {
            builtPodcastUrls = newUrls
            buildPodcastsSection()
            changed = true
        }
        if first || newState != builtRecentState {
            builtRecentState = newState
            buildContinueSection()
            changed = true
        }
        if first || newUpNext != builtUpNextGuids {
            builtUpNextGuids = newUpNext
            buildNewEpisodesSection()
            changed = true
        } else {
            // Same cards, but a batch may have started or finished while the user was
            // on another screen.
            updateSyncIndicator()
        }
        if changed { stackSections() }
    }

    // The guid list alone cannot tell that an episode has *moved*: coming back from
    // the player with ten more minutes listened produced an identical list, so the
    // rebuild was skipped and the Continue Listening progress bars stayed frozen at
    // whatever they showed when the screen was first built. Bucketing the position
    // at 30 s keeps this a cheap string compare while still catching real listening.
    private func recentFingerprint() -> [String] {
        return recentEpisodes.map { "\($0.guid)|\(Int($0.savedPosition() / 30))" }
    }

    // MARK: - Layout

    // UpNextManager streams one result per feed. This coalesces results that land
    // close together; ones that arrive seconds apart each rebuild, but only the New
    // Episodes section, which keeps that cheap.
    private func scheduleUpNextRebuild() {
        guard !rebuildScheduled else { return }
        rebuildScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self = self else { return }
            self.rebuildScheduled = false
            guard self.view.window != nil else { return }
            // Swapping cards out from under a finger kills the swipe, and a strip
            // appearing shifts the grid mid-scroll. Wait for the scrolling to settle.
            if self.isUserScrolling {
                self.scheduleUpNextRebuild()
                return
            }
            let refreshed = UpNextManager.shared.cachedUpNext(podcasts: self.podcasts,
                                                             inProgressGuids: self.inProgressGuids)
            let guids = refreshed.map { $0.1.guid }
            guard guids != self.builtUpNextGuids else { return }
            self.upNext = refreshed
            self.builtUpNextGuids = guids
            self.rebuildNewEpisodes()
        }
    }

    private var isUserScrolling: Bool {
        let scrollers: [UIScrollView?] = [scrollView, newEpisodesStrip]
        return scrollers.contains {
            guard let s = $0 else { return false }
            return s.isTracking || s.isDragging || s.isDecelerating
        }
    }

    private func rebuildNewEpisodes() {
        buildNewEpisodesSection()
        stackSections()
    }

    // Sections stack top to bottom; an empty one has zero height and takes no space.
    private func stackSections() {
        var y: CGFloat = 12
        for section in [continueSection, newEpisodesSection, podcastsSection] {
            section.frame.origin.y = y
            y += section.frame.height
        }
        scrollView.contentSize = CGSize(width: UIScreen.main.bounds.width, height: y + 80)
        // The grid's position may have just moved, so cells may have come into range.
        loadNearbyGridArt()
    }

    func scrollViewDidScroll(_ sv: UIScrollView) {
        // Only the page reports here. The strips tile themselves in layoutSubviews.
        guard sv === scrollView else { return }
        loadNearbyGridArt()
    }

    // Requests artwork for grid cells within one screen above or below the visible
    // area. A requested cover keeps its image, so each cell is requested at most once.
    private func loadNearbyGridArt() {
        guard !pendingGridArt.isEmpty, let sv = scrollView else { return }
        let h = sv.bounds.height
        guard h > 0 else { return }
        let top    = sv.contentOffset.y - h
        let bottom = sv.contentOffset.y + h * 2
        let base   = podcastsSection.frame.minY
        var stillPending: [(view: AsyncImageView, url: String)] = []
        for item in pendingGridArt {
            // The cell is the art's superview. Skip a cell that's no longer in the grid.
            // buildPodcastsSection clears the list anyway, so this is only a safety net.
            guard let cell = item.view.superview, cell.superview === podcastsSection else { continue }
            if base + cell.frame.maxY > top && base + cell.frame.minY < bottom {
                item.view.load(url: item.url)
            } else {
                stillPending.append(item)
            }
        }
        pendingGridArt = stillPending
    }

    // Keeps the section's stacked position; stackSections() sets that.
    private func resize(_ section: UIView, height: CGFloat) {
        section.frame = CGRect(x: 0, y: section.frame.minY,
                               width: UIScreen.main.bounds.width, height: height)
    }

    private func buildContinueSection() {
        continueSection.subviews.forEach { $0.removeFromSuperview() }
        guard !recentEpisodes.isEmpty else { resize(continueSection, height: 0); return }
        let w = UIScreen.main.bounds.width
        continueSection.addSubview(sectionHeader("Continue Listening", y: 0, w: w))
        // A fresh strip each time. There are at most 8 cards, and each one draws a
        // progress bar that its key wouldn't capture.
        let items = recentEpisodes
        let strip = CardStrip(frame: CGRect(x: 0, y: 34, width: w, height: CardStrip.height))
        strip.setCards(keys: items.map { $0.guid }, make: { [weak self] i in
            self?.episodeCard(items[i], index: i) ?? UIView()
        })
        continueSection.addSubview(strip)
        resize(continueSection, height: 34 + CardStrip.height + 16)
    }

    private func buildNewEpisodesSection() {
        // The strip survives rebuilds. Cards whose episode is still in the lane are kept
        // and moved, not rebuilt, so a result landing mid-batch adds one card instead
        // of redrawing the lane. The strip keeps its scroll position too: a result
        // must not throw the user back to the first card.
        let strip = newEpisodesStrip
        for v in newEpisodesSection.subviews where v !== strip { v.removeFromSuperview() }
        newEpisodesHeader = nil
        syncTag           = nil
        syncCountLabel    = nil

        // Keep the header (and its sync tag) up while a batch is running even with no
        // cards yet — that first stretch, when the lane is still empty, is exactly
        // when the user has no other sign that anything is happening.
        builtSyncing = UpNextManager.shared.isSyncing
        guard !upNext.isEmpty || builtSyncing else {
            dropNewEpisodesStrip()
            resize(newEpisodesSection, height: 0)
            return
        }
        let w = UIScreen.main.bounds.width
        let header = sectionHeader("New Episodes", y: 0, w: w)
        newEpisodesSection.addSubview(header)
        newEpisodesHeader = header
        if builtSyncing { showSyncTag() }
        guard !upNext.isEmpty else {
            dropNewEpisodesStrip()
            resize(newEpisodesSection, height: 34)
            return
        }

        let items = upNext
        let lane = strip ?? CardStrip(frame: CGRect(x: 0, y: 34, width: w, height: CardStrip.height))
        lane.setCards(keys: items.map { upNextCardKey($0.1, podcast: $0.0) }, make: { [weak self] i in
            self?.upNextCard(items[i].1, podcast: items[i].0, index: i) ?? UIView()
        }, canReuse: { card in
            // Only a card whose cover arrived. One still blank (failed, or still loading)
            // is rebuilt and asks for its cover again, as every card used to on a rebuild.
            card.subviews.contains { ($0 as? AsyncImageView)?.image != nil }
        })
        if lane.superview == nil { newEpisodesSection.addSubview(lane) }
        newEpisodesStrip = lane
        resize(newEpisodesSection, height: 34 + CardStrip.height + 16)
    }

    private func dropNewEpisodesStrip() {
        newEpisodesStrip?.removeFromSuperview()
        newEpisodesStrip = nil
    }

    private func buildPodcastsSection() {
        podcastsSection.subviews.forEach { $0.removeFromSuperview() }
        pendingGridArt = []
        let w = UIScreen.main.bounds.width
        podcastsSection.addSubview(sectionHeader("My Podcasts", y: 0, w: w))
        var y: CGFloat = 34

        if podcasts.isEmpty {
            let empty = emptyState(y: y, w: w)
            podcastsSection.addSubview(empty)
            y += 150
        } else {
            let cols:  CGFloat = 3
            let gap:   CGFloat = 10
            let pad:   CGFloat = 12
            let cellW = floor((w - pad * 2 - gap * (cols - 1)) / cols)
            let cellH = cellW + 34
            for (i, podcast) in podcasts.enumerated() {
                let col = CGFloat(i % 3)
                let row = CGFloat(i / 3)
                let cell = podcastCell(podcast, index: i, w: cellW, h: cellH)
                cell.frame = CGRect(x: pad + col * (cellW + gap),
                                    y: y + row * (cellH + gap),
                                    width: cellW, height: cellH)
                podcastsSection.addSubview(cell)
            }
            let rows = ceil(CGFloat(podcasts.count) / cols)
            y += rows * (cellH + gap)
        }

        resize(podcastsSection, height: y)
    }

    // MARK: - Sync indicator

    private func updateSyncIndicator() {
        let syncing = UpNextManager.shared.isSyncing
        // Same state, but the batch may have moved on to its next feed.
        guard syncing != builtSyncing else { updateSyncCount(); return }
        builtSyncing = syncing
        // With no cards yet the header only exists while syncing, so its appearing
        // or disappearing shifts everything below it — rebuild the section and restack.
        guard !upNext.isEmpty else { rebuildNewEpisodes(); return }
        if syncing { showSyncTag() } else { hideSyncTag() }
    }

    // A pill right after the header text: spinner + "3/12", so a long batch reads as
    // progress instead of an open-ended spin.
    private func showSyncTag() {
        guard let header = newEpisodesHeader, syncTag == nil else { return }

        // The header label is full-width, so measure the text to find where it ends.
        let sizing = UILabel()
        sizing.font = header.font
        sizing.text = header.text
        sizing.sizeToFit()

        let tagH: CGFloat = 18
        let tint = UIColor(red: 0.78, green: 0.64, blue: 0.92, alpha: 1)
        let tag = UIView(frame: CGRect(x: sizing.frame.width + 8, y: (header.bounds.height - tagH) / 2,
                                       width: tagH, height: tagH))
        tag.backgroundColor = UIColor(red: 0.53, green: 0.26, blue: 0.73, alpha: 0.25)
        // No clipsToBounds — nothing overflows, so the corner radius alone is enough
        // and the pill stays off the off-screen render path.
        tag.layer.cornerRadius = tagH / 2

        // .white (raw value 0) rather than the modern .medium — the iOS 6 runtime
        // doesn't know the newer style constants. Scaled down so the 20pt indicator
        // fits inside the pill.
        let spinner = UIActivityIndicatorView(style: .white)
        spinner.color = tint
        spinner.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        spinner.center = CGPoint(x: 13, y: tagH / 2)
        spinner.startAnimating()
        tag.addSubview(spinner)

        let count = UILabel(frame: CGRect(x: 23, y: 0, width: 0, height: tagH))
        count.backgroundColor = .clear
        count.textColor = tint
        count.font = UIFont.boldSystemFont(ofSize: 10)
        tag.addSubview(count)

        header.addSubview(tag)
        syncTag = tag
        syncCountLabel = count
        updateSyncCount()
    }

    // Fires once per feed, so it only touches frames when the text actually changed.
    private func updateSyncCount() {
        guard let tag = syncTag, let count = syncCountLabel else { return }
        let p = UpNextManager.shared.syncProgress
        let text = "\(p.current)/\(p.total)"
        guard count.text != text else { return }
        count.text = text
        count.sizeToFit()
        count.frame = CGRect(x: 23, y: 0, width: count.frame.width, height: tag.bounds.height)
        tag.frame.size.width = count.frame.maxX + 8
    }

    private func hideSyncTag() {
        syncTag?.removeFromSuperview()
        syncTag = nil
        syncCountLabel = nil
    }

    // MARK: - Subview factories

    // Strip cards: the card and every UIButton directly inside it carry the card's
    // index as their tag (the actions read it). CardStrip re-tags a card it moves, so
    // keep any new button a direct subview.

    private func upNextArtUrl(_ episode: Episode, podcast: Podcast) -> String {
        return episode.artworkUrl.isEmpty ? podcast.artworkUrl600 : episode.artworkUrl
    }

    // Everything an upNextCard shows. CardStrip keeps a card whose key is unchanged and
    // never redraws it, so leaving something out here would leave a stale card.
    private func upNextCardKey(_ episode: Episode, podcast: Podcast) -> String {
        return [podcast.feedUrl, episode.guid, episode.title,
                upNextArtUrl(episode, podcast: podcast)].joined(separator: "\u{1F}")
    }

    private func sectionHeader(_ text: String, y: CGFloat, w: CGFloat) -> UILabel {
        let l = UILabel(frame: CGRect(x: 16, y: y, width: w - 32, height: 26))
        l.text = text.uppercased()
        l.textColor = UIColor(red: 0.53, green: 0.26, blue: 0.73, alpha: 1)
        l.backgroundColor = .clear
        l.font = UIFont.boldSystemFont(ofSize: 11)
        return l
    }

    private func episodeCard(_ episode: Episode, index: Int) -> UIView {
        let card = UIView()
        card.backgroundColor = UIColor(white: 0.15, alpha: 1)
        card.layer.cornerRadius = 8
        card.clipsToBounds = true
        card.layer.shouldRasterize = true
        card.layer.rasterizationScale = UIScreen.main.scale
        card.tag = index

        let art = AsyncImageView(frame: CGRect(x: 0, y: 0, width: 120, height: 100))
        art.contentMode = .scaleAspectFill
        if !episode.artworkUrl.isEmpty { art.load(url: episode.artworkUrl) }
        card.addSubview(art)

        let lbl = UILabel(frame: CGRect(x: 6, y: 102, width: 108, height: 42))
        lbl.text = episode.title
        lbl.textColor = .white
        lbl.backgroundColor = .clear
        lbl.font = UIFont.systemFont(ofSize: 10)
        lbl.numberOfLines = 3
        card.addSubview(lbl)

        // Needs the episode's real length — a hardcoded assumed duration made
        // every episode past that mark read as complete.
        let pos = episode.savedPosition()
        let total = episode.totalDuration()
        if pos > 0 && total > 0 {
            let bar = UIView(frame: CGRect(x: 0, y: 98, width: 120, height: 3))
            bar.backgroundColor = UIColor(white: 0.2, alpha: 1)
            let fraction = min(1.0, pos / total)
            let fill = UIView(frame: CGRect(x: 0, y: 0, width: CGFloat(fraction) * 120, height: 3))
            fill.backgroundColor = UIColor(red: 0.53, green: 0.26, blue: 0.73, alpha: 1)
            bar.addSubview(fill)
            card.addSubview(bar)
        }

        // Tap-to-open target — transparent button covering the card (avoids
        // UITapGestureRecognizer + button conflict, same convention as MiniPlayerBar)
        let openBtn = UIButton(type: .custom)
        openBtn.frame = CGRect(x: 0, y: 0, width: 120, height: 150)
        openBtn.backgroundColor = .clear
        openBtn.tag = index
        openBtn.addTarget(self, action: #selector(episodeTapped(_:)), for: .touchUpInside)
        card.addSubview(openBtn)

        // Mark-as-played button — top-right corner, for episodes you don't want to finish
        let doneBtn = UIButton(type: .custom)
        doneBtn.frame = CGRect(x: 120 - 44 - 4, y: 4, width: 44, height: 20)
        doneBtn.backgroundColor = UIColor(white: 0, alpha: 0.55)
        doneBtn.layer.cornerRadius = 4
        doneBtn.setTitle("Done", for: .normal)
        doneBtn.setTitleColor(.white, for: .normal)
        doneBtn.titleLabel?.font = UIFont.boldSystemFont(ofSize: 9)
        doneBtn.tag = index
        doneBtn.addTarget(self, action: #selector(markPlayedTapped(_:)), for: .touchUpInside)
        card.addSubview(doneBtn)
        card.bringSubviewToFront(doneBtn)

        return card
    }

    private func upNextCard(_ episode: Episode, podcast: Podcast, index: Int) -> UIView {
        let card = UIView()
        card.backgroundColor = UIColor(white: 0.15, alpha: 1)
        card.layer.cornerRadius = 8
        card.clipsToBounds = true
        card.layer.shouldRasterize = true
        card.layer.rasterizationScale = UIScreen.main.scale
        card.tag = index

        let art = AsyncImageView(frame: CGRect(x: 0, y: 0, width: 120, height: 100))
        art.contentMode = .scaleAspectFill
        let artUrl = upNextArtUrl(episode, podcast: podcast)
        if !artUrl.isEmpty { art.load(url: artUrl) }
        card.addSubview(art)

        let lbl = UILabel(frame: CGRect(x: 6, y: 102, width: 108, height: 42))
        lbl.text = episode.title
        lbl.textColor = .white
        lbl.backgroundColor = .clear
        lbl.font = UIFont.systemFont(ofSize: 10)
        lbl.numberOfLines = 3
        card.addSubview(lbl)

        let openBtn = UIButton(type: .custom)
        openBtn.frame = CGRect(x: 0, y: 0, width: 120, height: 150)
        openBtn.backgroundColor = .clear
        openBtn.tag = index
        openBtn.addTarget(self, action: #selector(upNextTapped(_:)), for: .touchUpInside)
        card.addSubview(openBtn)

        // Mark-as-played button — lets the user dismiss an episode without playing it
        let doneBtn = UIButton(type: .custom)
        doneBtn.frame = CGRect(x: 120 - 44 - 4, y: 4, width: 44, height: 20)
        doneBtn.backgroundColor = UIColor(white: 0, alpha: 0.55)
        doneBtn.layer.cornerRadius = 4
        doneBtn.setTitle("Done", for: .normal)
        doneBtn.setTitleColor(.white, for: .normal)
        doneBtn.titleLabel?.font = UIFont.boldSystemFont(ofSize: 9)
        doneBtn.tag = index
        doneBtn.addTarget(self, action: #selector(upNextDoneTapped(_:)), for: .touchUpInside)
        card.addSubview(doneBtn)
        card.bringSubviewToFront(doneBtn)

        return card
    }

    private func podcastCell(_ podcast: Podcast, index: Int, w: CGFloat, h: CGFloat) -> UIView {
        let cell = UIView()
        cell.tag = index

        let art = AsyncImageView(frame: CGRect(x: 0, y: 0, width: w, height: w))
        art.contentMode = .scaleAspectFill
        art.clipsToBounds = true
        art.layer.cornerRadius = 6
        art.layer.shouldRasterize = true
        art.layer.rasterizationScale = UIScreen.main.scale
        art.backgroundColor = UIColor(white: 0.15, alpha: 1)
        let url = podcast.artworkUrl600.isEmpty ? podcast.artworkUrl : podcast.artworkUrl600
        // Requested by loadNearbyGridArt() once the cell is near the visible area.
        if !url.isEmpty { pendingGridArt.append((view: art, url: url)) }
        cell.addSubview(art)

        let lbl = UILabel(frame: CGRect(x: 0, y: w + 4, width: w, height: 28))
        lbl.text = podcast.title
        lbl.textColor = UIColor(white: 0.85, alpha: 1)
        lbl.backgroundColor = .clear
        lbl.font = UIFont.systemFont(ofSize: 10)
        lbl.textAlignment = .center
        lbl.numberOfLines = 2
        cell.addSubview(lbl)

        let tap = UITapGestureRecognizer(target: self, action: #selector(podcastTapped(_:)))
        cell.addGestureRecognizer(tap)
        return cell
    }

    private func emptyState(y: CGFloat, w: CGFloat) -> UIView {
        let v = UIView(frame: CGRect(x: 0, y: y, width: w, height: 140))

        let title = UILabel(frame: CGRect(x: 20, y: 18, width: w - 40, height: 24))
        title.text = "No podcasts yet"
        title.textColor = UIColor(white: 0.4, alpha: 1)
        title.backgroundColor = .clear
        title.font = UIFont.systemFont(ofSize: 15)
        title.textAlignment = .center
        v.addSubview(title)

        let sub = UILabel(frame: CGRect(x: 20, y: 46, width: w - 40, height: 18))
        sub.text = "Tap the search icon to find podcasts"
        sub.textColor = UIColor(white: 0.28, alpha: 1)
        sub.backgroundColor = .clear
        sub.font = UIFont.systemFont(ofSize: 12)
        sub.textAlignment = .center
        v.addSubview(sub)

        let btn = UIButton(type: .custom)
        btn.frame = CGRect(x: (w - 170) / 2, y: 78, width: 170, height: 34)
        btn.setTitle("Search Podcasts", for: .normal)
        btn.setTitleColor(.white, for: .normal)
        btn.titleLabel?.font = UIFont.boldSystemFont(ofSize: 14)
        btn.backgroundColor = UIColor(red: 0.53, green: 0.26, blue: 0.73, alpha: 1)
        btn.layer.cornerRadius = 17
        btn.addTarget(self, action: #selector(openSearch), for: .touchUpInside)
        v.addSubview(btn)

        return v
    }

    // MARK: - Actions

    @objc private func episodeTapped(_ sender: UIButton) {
        let ep = recentEpisodes[sender.tag]
        let podcast = podcasts.first { $0.title == ep.podcastTitle } ?? {
            let p = Podcast(); p.title = ep.podcastTitle
            p.artworkUrl600 = ep.artworkUrl; p.artworkUrl = ep.artworkUrl
            return p
        }()
        navigationController?.pushViewController(
            EpisodeDetailVC(episode: ep, podcast: podcast), animated: true)
    }

    @objc private func markPlayedTapped(_ sender: UIButton) {
        guard sender.tag < recentEpisodes.count else { return }
        let ep = recentEpisodes[sender.tag]
        ep.savePosition(0)
        // Without this the episode leaves Continue Listening and immediately
        // reappears in New Episodes: savedPosition() == 0 cannot distinguish
        // "never started" from "done with it". upNextDoneTapped already did both.
        Episode.markPlayed(guid: ep.guid)
        ep.autoDeleteIfEnabled()
        recentEpisodes.remove(at: sender.tag)
        builtRecentState = recentFingerprint()
        buildContinueSection()
        stackSections()
    }

    @objc private func upNextTapped(_ sender: UIButton) {
        guard sender.tag < upNext.count else { return }
        let (podcast, ep) = upNext[sender.tag]
        navigationController?.pushViewController(
            EpisodeDetailVC(episode: ep, podcast: podcast), animated: true)
    }

    @objc private func upNextDoneTapped(_ sender: UIButton) {
        guard sender.tag < upNext.count else { return }
        let (podcast, ep) = upNext[sender.tag]
        Episode.markPlayed(guid: ep.guid)
        ep.autoDeleteIfEnabled()
        LatestEpisodeCache.remove(feedUrl: podcast.feedUrl)
        upNext.remove(at: sender.tag)
        builtUpNextGuids = upNext.map { $0.1.guid }
        rebuildNewEpisodes()
    }

    @objc private func podcastTapped(_ tap: UITapGestureRecognizer) {
        guard let v = tap.view else { return }
        navigationController?.pushViewController(
            EpisodeListVC(podcast: podcasts[v.tag]), animated: true)
    }

    @objc private func openSearch() {
        navigationController?.pushViewController(SearchVC(), animated: true)
    }

    @objc private func openSettings() {
        navigationController?.pushViewController(SettingsVC(), animated: true)
    }

    @objc private func openDownloads() {
        navigationController?.pushViewController(DownloadsVC(), animated: true)
    }
}

// MARK: - CardStrip

// The horizontal strip of 120×150 cards used by Continue Listening and New Episodes.
// Above StripMath.buildAllUpTo cards, a card is built only when it first comes within
// a screen of the visible area. With ~150 subscriptions, building them all up front
// meant about 900 views and 150 artwork requests, queued ahead of whatever was on
// screen. Smaller strips still build every card up front, as before. A built card is
// never dropped while scrolling, as with the old strip, so scrolling back never
// reloads a cover.
//
// Building runs in layoutSubviews, which UIScrollView calls on every offset change
// (iOS 5+), so the strip needs no delegate.
private final class CardStrip: UIScrollView {
    static let height: CGFloat = 158

    private var keys: [String] = []
    private var makeCard: (Int) -> UIView = { _ in UIView() }
    private var live: [Int: UIView] = [:]   // card index -> built card

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator   = false
    }
    required init?(coder: NSCoder) { fatalError() }

    // Replaces the cards. A built card whose key is still present is kept and moved to
    // its new slot instead of being rebuilt, so the key must cover everything the card
    // shows. Only cards that `canReuse` accepts are kept. The rest are rebuilt, so their
    // artwork is requested again, as a full rebuild used to do. `make` builds card i on
    // demand, possibly long after this call, so it must read a snapshot of the data,
    // never live state.
    func setCards(keys newKeys: [String], make: @escaping (Int) -> UIView,
                  canReuse: (UIView) -> Bool = { _ in true }) {
        var oldKeys: [Int: String] = [:]
        for i in live.keys { oldKeys[i] = keys[i] }
        var next: [Int: UIView] = [:]
        var kept = Set<Int>()
        // new index -> old index
        for (newIndex, oldIndex) in StripMath.reuse(old: oldKeys, new: newKeys) {
            guard let card = live[oldIndex], canReuse(card) else { continue }
            place(card, at: newIndex)
            next[newIndex] = card
            kept.insert(oldIndex)
        }
        for (i, card) in live where !kept.contains(i) { card.removeFromSuperview() }

        keys     = newKeys
        makeCard = make
        live     = next
        contentSize = CGSize(width: StripMath.contentWidth(count: newKeys.count), height: CardStrip.height)
        // A shorter list must not leave the strip scrolled past its new end.
        let maxX = max(0, contentSize.width - bounds.width)
        if contentOffset.x > maxX { contentOffset = CGPoint(x: maxX, y: 0) }
        tile()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        tile()
    }

    // Builds the missing cards in StripMath.buildRange. Built cards stay.
    private func tile() {
        let w = bounds.width
        guard !keys.isEmpty, w > 0,
              let build = StripMath.buildRange(offsetX: contentOffset.x, width: w, count: keys.count)
        else { return }
        for i in build where live[i] == nil {
            let card = makeCard(i)
            place(card, at: i)
            addSubview(card)
            live[i] = card
        }
    }

    // The actions read the index from the tag, so a moved card is re-tagged.
    private func place(_ card: UIView, at i: Int) {
        card.frame = CGRect(x: StripMath.cardX(i), y: 4, width: StripMath.cardW, height: 150)
        card.tag = i
        for case let button as UIButton in card.subviews { button.tag = i }
    }
}

// Card geometry and the index logic behind CardStrip. It uses no UIKit, so it can
// be compiled and tested on a Mac.
private enum StripMath {
    static let inset: CGFloat = 12
    static let cardW: CGFloat = 120
    static let step:  CGFloat = 130   // card + 10 pt gap

    static func cardX(_ i: Int) -> CGFloat { return inset + step * CGFloat(i) }

    // 12 + 130 per card + 12, the width the strip has always had.
    static func contentWidth(count: Int) -> CGFloat { return inset * 2 + step * CGFloat(count) }

    // Up to this many cards, all of them are built up front, as the strip always did.
    // A typical library scrolls exactly as before, with no card built mid-scroll.
    // Building on demand is for large libraries only.
    static let buildAllUpTo = 30

    // The cards that should exist with the strip scrolled to offsetX: all of them for
    // a small list, otherwise those within one screen of the visible area.
    static func buildRange(offsetX x: CGFloat, width w: CGFloat, count: Int) -> ClosedRange<Int>? {
        if count > 0 && count <= buildAllUpTo { return 0...(count - 1) }
        return indexRange(fromX: x - w, toX: x + 2 * w, count: count)
    }

    // Indices of the cards that overlap fromX..<toX, or nil when none do.
    static func indexRange(fromX: CGFloat, toX: CGFloat, count: Int) -> ClosedRange<Int>? {
        guard count > 0, fromX.isFinite, toX.isFinite, toX > fromX else { return nil }
        // Card i covers cardX(i) ..< cardX(i) + cardW, so it overlaps when i > lo and i < hi.
        let lo = (fromX - inset - cardW) / step
        let hi = (toX - inset) / step
        // Clamped before converting: Int(_:) traps on a value outside Int's range.
        let first = Int(max(-1, min(CGFloat(count), floor(lo)))) + 1
        let last  = Int(max(-1, min(CGFloat(count), ceil(hi)))) - 1
        let a = max(0, first)
        let b = min(count - 1, last)
        return a <= b ? a...b : nil
    }

    // For each new index, the old index of a built card with the same key, if any.
    // Each old card is used at most once, so a duplicated key gets one fresh card.
    static func reuse(old: [Int: String], new: [String]) -> [Int: Int] {
        var byKey: [String: [Int]] = [:]
        for (i, key) in old.sorted(by: { $0.key < $1.key }) { byKey[key, default: []].append(i) }
        var moves: [Int: Int] = [:]
        for (j, key) in new.enumerated() {
            guard var candidates = byKey[key], !candidates.isEmpty else { continue }
            moves[j] = candidates.removeFirst()
            byKey[key] = candidates
        }
        return moves
    }
}
