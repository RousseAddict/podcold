import UIKit
import MediaPlayer

@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let nav = UINavigationController(rootViewController: HomeVC())
        nav.navigationBar.barStyle = .black
        nav.navigationBar.tintColor = UIColor(red: 0.53, green: 0.26, blue: 0.73, alpha: 1)
        let win = AppWindow(frame: UIScreen.main.bounds)
        window = win
        win.backgroundColor = UIColor(red: 0.1, green: 0.1, blue: 0.14, alpha: 1)
        win.rootViewController = nav
        win.makeKeyAndVisible()

        let barH: CGFloat = 60
        let barY = UIScreen.main.bounds.height - barH
        let miniBar = MiniPlayerBar(frame: CGRect(x: 0, y: barY, width: UIScreen.main.bounds.width, height: barH))
        miniBar.isHidden = true
        win.addSubview(miniBar)
        win.pinnedAboveRoot = miniBar

        // Clear ".part" sidecars left behind by downloads a crash or force-quit cut short.
        EpisodeDownloader.sweepStalePartFiles()

        return true
    }

    // Being backgrounded is the last reliable moment before the OS can kill the app
    // outright, and willTerminate covers a user swipe-kill. Without these, the 5-s
    // write throttle loses whatever was played since the last tick, and an episode
    // list change still queued for disk (PlistStore) is lost with the process.
    func applicationDidEnterBackground(_ application: UIApplication) {
        AudioPlayer.shared.flushPosition()
        PlistStore.waitForWrites()
    }

    func applicationWillTerminate(_ application: UIApplication) {
        AudioPlayer.shared.flushPosition()
        PlistStore.waitForWrites()
    }

    // MARK: - Remote control events (lock screen / headphone controls, iOS 6+)

    override var canBecomeFirstResponder: Bool { return true }

    func applicationDidBecomeActive(_ application: UIApplication) {
        becomeFirstResponder()
        application.beginReceivingRemoteControlEvents()
    }

    override func remoteControlReceived(with event: UIEvent?) {
        guard let event = event, event.type == .remoteControl else { return }
        let ap = AudioPlayer.shared
        switch event.subtype {
        case .remoteControlPlay:
            ap.resume()
        case .remoteControlPause:
            ap.pause()
        case .remoteControlTogglePlayPause:
            ap.isPlaying ? ap.pause() : ap.resume()
        default:
            break
        }
    }
}

// MARK: - AppWindow

// The mini player is a direct subview of the window, sitting above the root view.
// On iOS 6, closing a full-screen modal (the share sheet after Settings > Export)
// puts the root view controller's view back on the window *above* the bar, which
// then stayed buried under every screen until the app was restarted.
//
// Whenever UIKit re-adds the root view, or brings it to the front, the bar goes
// back directly above it. Directly above, not to the front: anything UIKit has
// put above the root view, such as a modal still animating out, stays on top.
private final class AppWindow: UIWindow {
    weak var pinnedAboveRoot: UIView?

    override func didAddSubview(_ subview: UIView) {
        super.didAddSubview(subview)
        restack(after: subview)
    }

    override func bringSubviewToFront(_ view: UIView) {
        super.bringSubviewToFront(view)
        restack(after: view)
    }

    private func restack(after moved: UIView) {
        guard let pinned = pinnedAboveRoot, pinned.superview === self,
              let root = rootViewController?.view, moved === root else { return }
        insertSubview(pinned, aboveSubview: root)
    }
}
