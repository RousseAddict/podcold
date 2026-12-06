import UIKit

class EpisodeListVC: UIViewController, UITableViewDataSource, UITableViewDelegate {
    // Read by EpisodeDetailVC to find an already-pushed list for the same feed
    let podcast: Podcast
    private var episodes: [Episode] = []
    private let tableView = UITableView()
    private var spinner: UIActivityIndicatorView!
    private var subscribeButton: UIButton!
    private var sectionHeaderView: UIView!
    private var sectionLabel: UILabel!
    private var emptyView: UIView!
    private var emptyLabel: UILabel!
    private var retryBtn: UIButton!

    // Load-more state. The pager holds the feed's bytes as far as the pages shown
    // so far, and fetches the next stretch with a byte range when asked for more.
    private let pager: FeedPager
    private var loadedLimit = FeedParser.pageSize
    private var hasMore = false
    private var isLoadingMore = false
    // A failed load-more keeps `hasMore` — the episodes are still out there — but
    // stops the scroll trigger from re-firing at a dead link until the footer is tapped.
    private var loadMoreFailed = false
    // Until the first feed response lands we cannot know whether there is more.
    // That response queues behind UpNextManager's batch on the serial feed lane,
    // so it can be slow — the footer has to say "working" rather than show
    // nothing, which reads as a dead control.
    private var initialLoadInFlight = false
    private var footerView: UIView!
    private var footerLabel: UILabel!
    private var footerSpinner: UIActivityIndicatorView!

    init(podcast: Podcast) {
        self.podcast = podcast
        pager = FeedPager(feedUrl: podcast.feedUrl, podcastTitle: podcast.title)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = podcast.title
        view.backgroundColor = UIColor(red: 0.1, green: 0.1, blue: 0.14, alpha: 1)

        tableView.frame            = view.bounds
        tableView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tableView.dataSource       = self
        tableView.delegate         = self
        tableView.backgroundColor  = .clear
        tableView.separatorColor   = UIColor(white: 0.2, alpha: 1)
        tableView.rowHeight        = 72
        tableView.contentInset     = UIEdgeInsets(top: 0, left: 0, bottom: 60, right: 0)
        tableView.tableHeaderView  = buildHeaderView()
        view.addSubview(tableView)

        spinner = UIActivityIndicatorView(style: .whiteLarge)
        spinner.center = view.center
        spinner.hidesWhenStopped = true
        view.addSubview(spinner)

        // Empty state — shown when load completes with 0 episodes
        let w = UIScreen.main.bounds.width
        let midY = view.bounds.height / 2

        emptyView = UIView(frame: view.bounds)
        emptyView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        emptyView.isHidden = true

        emptyLabel = UILabel(frame: CGRect(x: 20, y: midY - 50, width: w - 40, height: 44))
        emptyLabel.textAlignment = .center
        emptyLabel.textColor = UIColor(white: 0.55, alpha: 1)
        emptyLabel.backgroundColor = .clear
        emptyLabel.font = UIFont.systemFont(ofSize: 15)
        emptyLabel.numberOfLines = 2
        emptyView.addSubview(emptyLabel)

        retryBtn = UIButton(type: .custom)
        retryBtn.frame = CGRect(x: (w - 140) / 2, y: midY + 10, width: 140, height: 40)
        retryBtn.setTitle("Retry", for: .normal)
        retryBtn.setTitleColor(UIColor(red: 0.53, green: 0.26, blue: 0.73, alpha: 1), for: .normal)
        retryBtn.layer.borderColor = UIColor(red: 0.53, green: 0.26, blue: 0.73, alpha: 1).cgColor
        retryBtn.layer.borderWidth = 1
        retryBtn.layer.cornerRadius = 20
        retryBtn.titleLabel?.font = UIFont.systemFont(ofSize: 15)
        retryBtn.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)
        emptyView.addSubview(retryBtn)

        view.addSubview(emptyView)

        // Sticky "EPISODES · N" bar. One persistent instance, not one per
        // viewForHeaderInSection call, so updateSectionTitle() can refresh the
        // count without a reloadData().
        sectionHeaderView = UIView(frame: CGRect(x: 0, y: 0, width: w, height: 28))
        // Must be opaque: the table's background is .clear, so a see-through
        // section header lets rows scroll through it while it is pinned.
        sectionHeaderView.backgroundColor = UIColor(red: 0.13, green: 0.13, blue: 0.17, alpha: 1)

        sectionLabel = UILabel(frame: CGRect(x: 16, y: 0, width: w - 32, height: 27))
        sectionLabel.backgroundColor = .clear
        sectionLabel.textColor = UIColor(red: 0.53, green: 0.26, blue: 0.73, alpha: 1)
        sectionLabel.font = UIFont.boldSystemFont(ofSize: 11)
        sectionHeaderView.addSubview(sectionLabel)

        let hairline = UIView(frame: CGRect(x: 0, y: 27, width: w, height: 1))
        hairline.backgroundColor = UIColor(white: 0.2, alpha: 1)
        sectionHeaderView.addSubview(hairline)

        // Load-more footer. Attached to tableFooterView only while there is more
        // to fetch, so it doubles as the "you've reached the end" signal.
        footerView = UIView(frame: CGRect(x: 0, y: 0, width: w, height: 64))
        footerView.backgroundColor = .clear

        footerSpinner = UIActivityIndicatorView(style: .white)
        footerSpinner.frame = CGRect(x: (w - 20) / 2, y: 10, width: 20, height: 20)
        footerSpinner.hidesWhenStopped = true
        footerView.addSubview(footerSpinner)

        footerLabel = UILabel(frame: CGRect(x: 20, y: 36, width: w - 40, height: 20))
        footerLabel.textAlignment = .center
        footerLabel.backgroundColor = .clear
        footerLabel.textColor = UIColor(white: 0.55, alpha: 1)
        footerLabel.font = UIFont.systemFont(ofSize: 14)
        footerView.addSubview(footerLabel)

        // Transparent button rather than a tap gesture — on iOS 6 a recognizer on
        // a container fires alongside its subviews' taps. Also a manual fallback
        // if the scroll trigger is missed.
        let footerBtn = UIButton(type: .custom)
        footerBtn.frame = footerView.bounds
        footerBtn.backgroundColor = .clear
        footerBtn.addTarget(self, action: #selector(loadMoreTapped), for: .touchUpInside)
        footerView.addSubview(footerBtn)

        // Show whatever we had last time before the first reloadData, so the table
        // arrives populated instead of empty-with-a-spinner.
        episodes = EpisodeListCache.cached(feedUrl: podcast.feedUrl)
        updateSectionTitle()

        load()
    }

    // MARK: — Header

    private func buildHeaderView() -> UIView {
        let w = UIScreen.main.bounds.width
        let pad: CGFloat = 16
        let artSize: CGFloat = 88
        let gap: CGFloat = 12
        let textX = pad + artSize + gap
        let textW = w - textX - pad

        let header = UIView()
        header.backgroundColor = .clear

        let art = AsyncImageView(frame: CGRect(x: pad, y: pad, width: artSize, height: artSize))
        art.contentMode = .scaleAspectFill
        art.clipsToBounds = true
        art.layer.cornerRadius = 6
        art.layer.shouldRasterize = true
        art.layer.rasterizationScale = UIScreen.main.scale
        art.backgroundColor = UIColor(white: 0.15, alpha: 1)
        let url = podcast.artworkUrl600.isEmpty ? podcast.artworkUrl : podcast.artworkUrl600
        if !url.isEmpty { art.load(url: url) }
        header.addSubview(art)

        let titleLabel = UILabel()
        titleLabel.text = podcast.title
        titleLabel.textColor = .white
        titleLabel.backgroundColor = .clear
        titleLabel.font = UIFont.boldSystemFont(ofSize: 16)
        titleLabel.numberOfLines = 2
        // sizeThatFits is a plain UIView method (iOS 2+). NSString's
        // boundingRect(with:)/size(withAttributes:) are iOS 7+ and would crash
        // on iOS 6.
        let titleH = titleLabel.sizeThatFits(
            CGSize(width: textW, height: .greatestFiniteMagnitude)).height
        titleLabel.frame = CGRect(x: textX, y: pad, width: textW, height: titleH)
        header.addSubview(titleLabel)

        var bottom = pad + titleH
        if !podcast.author.isEmpty {
            let authorLabel = UILabel(frame: CGRect(x: textX, y: bottom + 2, width: textW, height: 18))
            authorLabel.text = podcast.author
            authorLabel.textColor = UIColor(white: 0.55, alpha: 1)
            authorLabel.backgroundColor = .clear
            authorLabel.font = UIFont.systemFont(ofSize: 13)
            header.addSubview(authorLabel)
            bottom += 2 + 18
        }

        subscribeButton = UIButton(type: .custom)
        // Pin to the artwork's bottom edge when the text block is short, so the
        // button doesn't float mid-height next to a one-line title.
        let btnY = max(bottom + 10, pad + artSize - 30)
        subscribeButton.frame = CGRect(x: textX, y: btnY, width: 124, height: 30)
        subscribeButton.layer.cornerRadius = 15
        subscribeButton.layer.borderWidth = 1
        subscribeButton.titleLabel?.font = UIFont.systemFont(ofSize: 14)
        subscribeButton.addTarget(self, action: #selector(toggleSubscribe), for: .touchUpInside)
        header.addSubview(subscribeButton)
        updateSubscribeButton()

        header.frame = CGRect(x: 0, y: 0, width: w,
                              height: max(pad + artSize, btnY + 30) + 14)
        return header
    }

    private func updateSubscribeButton() {
        let purple = UIColor(red: 0.53, green: 0.26, blue: 0.73, alpha: 1)
        if Podcast.isSubscribed(feedUrl: podcast.feedUrl) {
            subscribeButton.setTitle("Subscribed", for: .normal)
            subscribeButton.setTitleColor(UIColor(white: 0.45, alpha: 1), for: .normal)
            subscribeButton.layer.borderColor = UIColor(white: 0.25, alpha: 1).cgColor
            subscribeButton.backgroundColor = .clear
        } else {
            subscribeButton.setTitle("Subscribe", for: .normal)
            subscribeButton.setTitleColor(.white, for: .normal)
            subscribeButton.layer.borderColor = purple.cgColor
            subscribeButton.backgroundColor = purple
        }
    }

    // The feed is paged a stretch at a time, so until it runs out the count on
    // screen is a floor, not a total.
    private func updateSectionTitle() {
        sectionLabel.text = hasMore
            ? "EPISODES · \(episodes.count)+"
            : "EPISODES · \(episodes.count)"
    }

    private func load() {
        emptyView.isHidden = true
        // Only spin when there is nothing to look at; a background refresh over
        // already-visible rows should be invisible.
        if episodes.isEmpty { spinner.startAnimating() }

        initialLoadInFlight = true
        updateFooter()
        // Stand the background batch down so this request — the one the user is
        // waiting on — gets the feed lane next instead of after every subscription.
        UpNextManager.shared.suspend()

        pager.load(limit: FeedParser.pageSize) { [weak self] eps, more in
            // Before the weak-self guard: the batch must restart even if this
            // screen was popped mid-request.
            UpNextManager.shared.resume()
            guard let self = self else { return }
            self.initialLoadInFlight = false
            self.spinner.stopAnimating()

            if let eps = eps {
                self.episodes = eps
                self.loadedLimit = FeedParser.pageSize
                self.hasMore = more
                self.updateSectionTitle()
                self.tableView.reloadData()
                self.updateFooter()
                // `hasMore` may have just flipped true under a user who is already
                // scrolled to the bottom of the cached rows — nothing further will
                // move, so nothing else would ever trigger the first page.
                self.maybeLoadMore()
                // Only the first page is cached — EpisodeListVC.viewDidLoad reads
                // this synchronously, and a 200-episode plist would stall it.
                EpisodeListCache.store(feedUrl: self.podcast.feedUrl, episodes: eps)
                return
            }

            // Refresh failed. Keep the cached rows on screen — replacing real
            // episodes with an error because the network blipped is worse than
            // showing slightly stale ones. Drop the footer either way, or its
            // spinner spins forever.
            self.updateFooter()
            guard self.episodes.isEmpty else { return }
            self.emptyLabel.text = "Could not load episodes.\nCheck your connection."
            self.emptyView.isHidden = false
        }
    }

    @objc private func retryTapped() { load() }

    // MARK: — Load more

    @objc private func loadMoreTapped() { loadMore() }

    private func loadMore() {
        guard hasMore, !isLoadingMore else { return }
        isLoadingMore = true
        loadMoreFailed = false
        updateFooter()

        let next = loadedLimit + FeedParser.pageSize
        // Usually a network request now — the next stretch of the feed — so take
        // the lane off the background batch, as load() does.
        UpNextManager.shared.suspend()
        pager.load(limit: next) { [weak self] eps, more in
            UpNextManager.shared.resume()
            guard let self = self else { return }
            self.isLoadingMore = false
            if let eps = eps {
                // A deeper parse re-reads from the top, so it is a superset of what
                // is already shown.
                if eps.count > self.episodes.count {
                    self.episodes = eps
                    self.tableView.reloadData()
                }
                self.loadedLimit = next
                self.hasMore = more
            } else {
                self.loadMoreFailed = true
            }
            self.updateSectionTitle()
            self.updateFooter()
        }
    }

    private func updateFooter() {
        // Show it while there is more to fetch, and also while the first feed
        // response is still outstanding over cached rows — during that window
        // `hasMore` is false only because we don't know yet.
        let show = hasMore || (initialLoadInFlight && !episodes.isEmpty)
        guard show else {
            footerSpinner.stopAnimating()
            tableView.tableFooterView = nil
            return
        }
        if isLoadingMore || initialLoadInFlight {
            footerLabel.text = "Loading older episodes…"
            footerSpinner.startAnimating()
        } else if loadMoreFailed {
            footerLabel.text = "Couldn't load · Tap to retry"
            footerSpinner.stopAnimating()
        } else {
            footerLabel.text = "Load older episodes"
            footerSpinner.stopAnimating()
        }
        if tableView.tableFooterView !== footerView { tableView.tableFooterView = footerView }
    }

    @objc private func toggleSubscribe() {
        var subs = Podcast.loadSubscriptions()
        if subs.contains(where: { $0.feedUrl == podcast.feedUrl }) {
            subs.removeAll { $0.feedUrl == podcast.feedUrl }
            LatestEpisodeCache.remove(feedUrl: podcast.feedUrl)
            EpisodeListCache.remove(feedUrl: podcast.feedUrl)
        } else {
            subs.append(podcast)
        }
        Podcast.saveSubscriptions(subs)
        updateSubscribeButton()
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { episodes.count }

    // Suppressed while empty so the error and first-load states don't show an
    // "EPISODES · 0" bar over the empty view.
    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        return episodes.isEmpty ? nil : sectionHeaderView
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        return episodes.isEmpty ? 0 : 28
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "ep") ??
                   UITableViewCell(style: .subtitle, reuseIdentifier: "ep")
        let ep = episodes[indexPath.row]

        cell.textLabel?.text          = ep.title
        cell.textLabel?.textColor     = .white
        cell.textLabel?.numberOfLines = 2
        cell.textLabel?.backgroundColor = .clear

        let localFile = ep.localPath()
        var detail = ep.pubDate.isEmpty ? ep.duration : "\(ep.pubDate)  \(ep.duration)"
        if localFile != nil { detail = detail.isEmpty ? "Offline" : "\(detail) · Offline" }
        cell.detailTextLabel?.text      = detail
        cell.detailTextLabel?.textColor = localFile != nil
            ? UIColor(red: 0.53, green: 0.26, blue: 0.73, alpha: 1)
            : UIColor(white: 0.55, alpha: 1)
        cell.detailTextLabel?.backgroundColor = .clear

        cell.backgroundColor = .clear
        cell.accessoryType   = .disclosureIndicator
        return cell
    }

    // Level trigger, not an edge one. `willDisplay` fires only at the instant a
    // cell scrolls into view — and on first entry the rows are already on screen
    // from the cache while `hasMore` is still false, so the bail-out in loadMore()
    // consumed the only trigger those cells would ever get, and it took a bounce
    // past the bottom to re-display them. Re-evaluating on every scroll tick means
    // a late `hasMore` still fires.
    func scrollViewDidScroll(_ scrollView: UIScrollView) { maybeLoadMore() }

    // The tallest iPhone screen (4-inch). A first page (header + 20 rows of 72 pt +
    // footer) is at least ~1,620 pt, which leaves ~660 pt below a 960 pt iPad list,
    // so an iPad's full screen of lead loaded page 2 the moment a podcast opened.
    // Every iPhone's list is at most this tall, so iPhones keep exactly one screen.
    private static let maxLoadMoreLead: CGFloat = 568

    private func maybeLoadMore() {
        guard hasMore, !isLoadingMore, !loadMoreFailed, tableView.bounds.height > 0 else { return }
        let remaining = tableView.contentSize.height
            - tableView.contentOffset.y
            - tableView.bounds.height
        // One screenful of lead time, capped for the iPad.
        if remaining < min(tableView.bounds.height, EpisodeListVC.maxLoadMoreLead) { loadMore() }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        navigationController?.pushViewController(
            EpisodeDetailVC(episode: episodes[indexPath.row], podcast: podcast), animated: true)
    }
}
