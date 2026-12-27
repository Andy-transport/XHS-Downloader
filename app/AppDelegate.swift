import UIKit
import WebKit
import Photos
import AVFoundation

// Professional Tool 1.0.0 build 22 — Swift + UIKit + WebKit + Photos
// + AVFoundation. Merged build: the original Xiaohongshu + Douyin
// downloader (build 11) plus DKTool's features reimplemented in
// Swift (Kuaishou parsing, audio extraction, Douyin quality
// candidates). Native Apple UI, SDK 27.2.
// Flow: paste a Xiaohongshu or Douyin share text/link -> detect platform ->
// resolve short links (xhslink / v.douyin.com) -> hidden WKWebView loads
// the note page and extracts the embedded state (Xiaohongshu:
// window.__INITIAL_STATE__; Douyin: RENDER_DATA / _ROUTER_DATA /
// _SSR_HYDRATED_DATA; fallback: fetch the page HTML and parse the same
// state, then a raw CDN URL scan) -> grid of original images / video ->
// save selected items to Photos.
// Xiaohongshu originals live on sns-img-bd.xhscdn.com; the watermark the
// app adds when long-press saving is NOT burned into the original file.
// Douyin videos: play_addr url_list with "playwm" replaced by "play" for
// the watermark-free stream (original playwm URL kept as fallback).
// Personal use only: respect the original author, no commercial reuse.
// Built with iOS SDK 26.5 (Xcode 26.6) via GitHub Actions swiftc,
// unsigned IPA, sideload with your own Apple ID.
@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        window = UIWindow(frame: UIScreen.main.bounds)
        window?.rootViewController = SplashViewController()
        window?.makeKeyAndVisible()
        return true
    }
}

// MARK: - Splash (Professional Tool, build 12)
//
// User-supplied light/dark splash images (white bg + black text in
// light mode, black bg + white text in dark mode, "Professional
// Tool" at the bottom). The image view fills the whole screen with
// .scaleAspectFit over a systemBackground view background: the
// image background is solid white/black, so on any screen size the
// image fits entirely (text never cropped) and the surrounding
// area blends seamlessly — no visible bars, auto-fits every size.

class SplashViewController: UIViewController {
    private var splashImageView: UIImageView!

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        splashImageView = UIImageView()
        splashImageView.contentMode = .scaleAspectFit
        splashImageView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(splashImageView)
        NSLayoutConstraint.activate([
            splashImageView.topAnchor.constraint(equalTo: view.topAnchor),
            splashImageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            splashImageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            splashImageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        refreshSplashImage()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, let window = self.view.window else { return }
            let main = DownloaderViewController()
            UIView.transition(with: window, duration: 0.25, options: .transitionCrossDissolve, animations: {
                window.rootViewController = main
            }, completion: nil)
        }
    }

    func refreshSplashImage() {
        let dark = traitCollection.userInterfaceStyle == .dark
        let name = dark ? "SplashDark" : "SplashLight"
        if let path = Bundle.main.path(forResource: name, ofType: "jpg") {
            splashImageView.image = UIImage(contentsOfFile: path)
        } else {
            splashImageView.image = UIImage(named: name)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        refreshSplashImage()
    }
}

// MARK: - Models

struct MediaItem {
    let id: String
    let kind: String // "image" or "video"
    let primaryURL: String
    let fallbackURL: String?
    let thumbURL: String
    let duration: Double // seconds, 0 when unknown
    let platform: String // "xhs" / "douyin" / "kuaishou" (drives the Referer header)
    // All video URL candidates, in try order (build 8). For Douyin:
    // every play_addr URL's play variant, then every original playwm
    // URL, then download_addr URLs. For XHS video: primary + fallback.
    // Empty for images and for items built before build 8 — the
    // download loop falls back to primaryURL/fallbackURL then.
    let videoURLs: [String]
    // Direct audio URLs + title from the note's music info (build 12,
    // DKTool audio feature). Empty when the platform gave none; the
    // audio button then extracts audio from the video instead.
    let audioURLs: [String]
    let audioTitle: String
    // Douyin quality options (build 14): label ("4K"/"1080p"/"720p"/
    // "360p") -> aweme play URL for that ratio. Empty for other
    // platforms; the quality picker only shows when this is filled.
    let qualityURLs: [String: String]
    // Explicit init (build 8 fix): the build-8 run failed with
    // "extra argument 'videoURLs' in call" at both call sites that
    // pass it, so the memberwise init is not relied on anymore.
    init(id: String, kind: String, primaryURL: String, fallbackURL: String?, thumbURL: String, duration: Double, platform: String, videoURLs: [String] = [], audioURLs: [String] = [], audioTitle: String = "", qualityURLs: [String: String] = [:]) {
        self.id = id
        self.kind = kind
        self.primaryURL = primaryURL
        self.fallbackURL = fallbackURL
        self.thumbURL = thumbURL
        self.duration = duration
        self.platform = platform
        self.videoURLs = videoURLs
        self.audioURLs = audioURLs
        self.audioTitle = audioTitle
        self.qualityURLs = qualityURLs
    }
}

struct NoteInfo {
    let title: String
    let author: String
    let kind: String // 图文 / 视频
    let pageURL: String
}

// MARK: - Pure helpers (link / URL resolution, mirrored by /tmp/xhs_test.py)

let xhsDesktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
let xhsReferer = "https://www.xiaohongshu.com/"
let douyinReferer = "https://www.douyin.com/"
let kuaishouReferer = "https://v.m.chenzhongtech.com/"
let wechatReferer = "https://channels.weixin.qq.com/"
// Kuaishou mobile pages (and DKTool) use an iPhone Safari UA; the
// desktop UA gets a different, emptier page from chenzhongtech.
let kuaishouMobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

// MARK: - Redirect-preserving downloads (build 4)
//
// Douyin/XHS media hosts redirect across hosts (e.g. v*-web.douyin.com
// -> aweme.snssdk.com), and URLSession drops custom headers (User-Agent,
// Referer) on cross-host redirects, so the CDN answers 403 and the error
// page was saved as if it were the media file. This delegate re-applies
// the original request's headers to every redirect, and the shared session
// below is used by all media downloads (fetchData, downloadVideoURL, and
// the thumbnail load).

final class RedirectPreservingDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        var redirected = request
        if let ua = task.originalRequest?.value(forHTTPHeaderField: "User-Agent") {
            redirected.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        if let referer = task.originalRequest?.value(forHTTPHeaderField: "Referer") {
            redirected.setValue(referer, forHTTPHeaderField: "Referer")
        }
        completionHandler(redirected)
    }
}

let redirectDelegate = RedirectPreservingDelegate()

let mediaSession: URLSession = {
    let config = URLSessionConfiguration.default
    // mediaSession must share the cookie store that syncWebViewCookies
    // writes into (see below); without this the downloads go out without
    // the page's session cookies.
    config.httpCookieStorage = .shared
    config.httpShouldSetCookies = true
    return URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
}()

// Plain session for Douyin video downloads (build 18): no cookies,
// no header-preserving redirect delegate — redirects are followed
// naturally, like DKTool's plain NSURLSession downloader. The
// cookie-carrying mediaSession path kept receiving non-MP4 error
// pages from Douyin's CDN.
let douyinSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    return URLSession(configuration: config)
}()

// Copy the hidden WKWebView's cookies into HTTPCookieStorage.shared,
// which mediaSession reads from. WebKit keeps its own cookie store,
// separate from URLSession's: after the note page loads, Douyin has set
// session cookies (ttwid / __ac_nonce) that its play URLs are bound to,
// and a download without them answers 403 even with the right headers.
// Only platform cookies are copied; unrelated cookies are left alone.
// Runs asynchronously; the extractor runs after this call is issued and
// the downloads happen later at save time, so ordering is fine.
func syncWebViewCookies(from webView: WKWebView) {
    webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
        let store = HTTPCookieStorage.shared
        for cookie in cookies {
            let domain = cookie.domain.lowercased()
            if domain.contains("douyin.com") || domain.contains("xhscdn.com") || domain.contains("xiaohongshu.com") || domain.contains("kuaishou.com") || domain.contains("chenzhongtech.com") || domain.contains("yximgs.com") {
                store.setCookie(cookie)
            }
        }
    }
}

// Build a media request with the desktop UA and the platform Referer.
func mediaRequest(urlString: String, platform: String = "xhs", timeout: TimeInterval = 60) -> URLRequest? {
    guard let url = URL(string: urlString) else { return nil }
    var request = URLRequest(url: url)
    request.setValue((platform == "douyin" || platform == "wechat") ? kuaishouMobileUA : xhsDesktopUA, forHTTPHeaderField: "User-Agent")
    request.setValue(platform == "douyin" ? douyinReferer : (platform == "kuaishou" ? kuaishouReferer : (platform == "wechat" ? wechatReferer : xhsReferer)), forHTTPHeaderField: "Referer")
    request.timeoutInterval = timeout
    return request
}

// Human-readable byte count ("40.2 KB"), shared by fileSizeText and
// the WebView download diagnostics, so an invalid file can be told
// apart from a truncated download.
func byteCountText(_ bytes: Int) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    return String(format: "%.1f KB", Double(bytes) / 1024.0)
}

// Short sanitized preview of a downloaded file's first bytes, for
// failure messages: the first ~80 printable characters with
// non-printables stripped. It only tells whether the "video" is an
// HTML page, a JSON error, or something else — never a URL or a long
// body, so no signed URL can leak into the alert.
func contentPreviewText(_ data: Data) -> String {
    let text = String(decoding: data.prefix(512), as: UTF8.self)
    let printable = text.unicodeScalars
        .filter { $0.value >= 0x20 && $0.value != 0x7F && $0.value != 0xFFFD }
        .map(String.init).joined()
    let trimmed = printable.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return "" }
    return "，内容开头：" + String(trimmed.prefix(80))
}

func contentPreviewText(_ fileURL: URL) -> String {
    guard let handle = try? FileHandle(forReadingFrom: fileURL),
          let head = try? handle.read(upToCount: 512) else { return "" }
    defer { try? handle.close() }
    return contentPreviewText(head)
}

// Human-readable file size for failure messages ("1.2 KB").
func fileSizeText(_ fileURL: URL) -> String {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
          let size = attrs[.size] as? NSNumber else { return "未知大小" }
    return byteCountText(size.intValue)
}

// True when the file is bigger than 10 KB and bytes 4..<8 are "ftyp".
// A 403 error page saved as .mp4 fails this check.
func isValidMP4(_ fileURL: URL) -> Bool {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
          let size = attrs[.size] as? NSNumber, size.intValue > 10 * 1024,
          let handle = try? FileHandle(forReadingFrom: fileURL) else { return false }
    defer { try? handle.close() }
    guard let header = try? handle.read(upToCount: 12), header.count >= 8 else { return false }
    return header[4] == 0x66 && header[5] == 0x74 && header[6] == 0x79 && header[7] == 0x70 // "ftyp"
}

// Data-based variant of isValidMP4 for bytes assembled in memory
// (WebView download, build 6): bigger than 10 KB and bytes 4..<8 are
// "ftyp". Same threshold and header check as the file version.
func isValidMP4Data(_ data: Data) -> Bool {
    guard data.count > 10 * 1024, data.count >= 8 else { return false }
    return data[4] == 0x66 && data[5] == 0x74 && data[6] == 0x79 && data[7] == 0x70 // "ftyp"
}

enum SharePlatform: String {
    case xiaohongshu = "xhs"
    case douyin = "douyin"
    case kuaishou = "kuaishou"
    case wechat = "wechat"
}

// Platform detection from the pasted URL: douyin.com / iesdouyin.com /
// v.douyin.com -> Douyin; xiaohongshu.com / xhslink.com / xhslink.cn -> Xiaohongshu.
func detectPlatform(from urlString: String) -> SharePlatform? {
    let lower = urlString.lowercased()
    if lower.contains("weixin.qq.com/sph/") || lower.contains("channels.weixin.qq.com") { return .wechat }
    if lower.contains("douyin.com") || lower.contains("iesdouyin.com") { return .douyin }
    if lower.contains("kuaishou.com") || lower.contains("chenzhongtech.com") || lower.contains("gifshow.com") { return .kuaishou }
    if lower.contains("xiaohongshu.com") || lower.contains("xhslink.com") || lower.contains("xhslink.cn") { return .xiaohongshu }
    return nil
}

// Extract the numeric Douyin video/note id: /video/<id>, /note/<id>,
// /share/video/<id>, /share/note/<id>, /share/slides/<id>. Ids are
// 19 digits in practice; accept 6-20 digits.
func extractDouyinID(from urlString: String) -> String? {
    let pattern = "(?:/video/|/note/|/share/(?:video|note|slides)/)(\\d{6,20})"
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
    let range = NSRange(urlString.startIndex..., in: urlString)
    guard let match = regex.firstMatch(in: urlString, options: [], range: range),
          let idRange = Range(match.range(at: 1), in: urlString) else { return nil }
    return String(urlString[idRange])
}

func buildDouyinPageURL(videoID: String) -> String {
    // Mobile share page, like DKTool (build 22): the desktop
    // page's play URLs kept failing our downloads.
    return "https://m.douyin.com/share/note/\(videoID)"
}


// Douyin quality options by label (build 14): the picker shows
// 4K / 1080p / 720p / 360p (user's list); each label maps to the
// aweme play URL with that ratio. The selected label's URL is
// tried first at save time (DKTool's route); every other candidate
// stays as fallback, so a dead ratio URL never blocks the save.
let douyinQualityLabels = ["4K", "1080p", "720p", "360p"]

func douyinQualityURLMap(playURLs: [String]) -> [String: String] {
    var vid = ""
    for url in playURLs {
        if let range = url.range(of: "video_id=") {
            let rest = url[range.upperBound...]
            let id = rest.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" })
            if id.count >= 20 { vid = String(id); break }
        }
    }
    guard !vid.isEmpty else { return [:] }
    let ratios = ["4K": "4k", "1080p": "1080p", "720p": "720p", "360p": "360p"]
    var out: [String: String] = [:]
    for (label, ratio) in ratios {
        out[label] = "https://aweme.snssdk.com/aweme/v1/play/?video_id=\(vid)&ratio=\(ratio)&line=0"
    }
    return out
}

// Kuaishou photo id (build 12, DKTool reimplementation): from
// ?photoId=<id> or /fw/photo/<id> or /fw/long-video/<id>.
// DKTool's patterns: [?&]photoId=([A-Za-z0-9_\-]{6,}) and
// /fw/(?:photo|long-video)/([A-Za-z0-9_\-]{6,}).
func extractKuaishouPhotoID(from urlString: String) -> String? {
    let patterns = ["[?&]photoId=([A-Za-z0-9_\\-]{6,})", "/fw/(?:photo|long-video)/([A-Za-z0-9_\\-]{6,})"]
    for pattern in patterns {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { continue }
        let range = NSRange(urlString.startIndex..., in: urlString)
        if let match = regex.firstMatch(in: urlString, options: [], range: range),
           let idRange = Range(match.range(at: 1), in: urlString) {
            return String(urlString[idRange])
        }
    }
    return nil
}

func buildKuaishouPageURL(photoID: String) -> String {
    return "https://v.m.chenzhongtech.com/fw/photo/\(photoID)"
}

// Douyin quality candidates (build 12, DKTool reimplementation):
// DKTool probes https://aweme.snssdk.com/aweme/v1/play/ with
// video_id + ratio (1080p / 720p / 540p / 360p). The video_id is
// taken from the play_addr URLs the page state already gave us;
// these URLs are appended after the page-state candidates, in
// quality order, so the download loop tries them as extra sources.
func douyinQualityCandidates(playURLs: [String]) -> [String] {
    var vid = ""
    for url in playURLs {
        if let range = url.range(of: "video_id=") {
            let rest = url[range.upperBound...]
            let id = rest.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" })
            if id.count >= 20 { vid = String(id); break }
        }
    }
    guard !vid.isEmpty else { return [] }
    return ["4k", "1080p", "720p", "360p"].map { "https://aweme.snssdk.com/aweme/v1/play/?video_id=\(vid)&ratio=\($0)&line=0" }
}

// Douyin video URLs: primary = first play_addr URL with "playwm"
// replaced by "play" (watermark-free stream); fallback = the original
// playwm URL. When no URL contains playwm, primary is the first URL.
func resolveDouyinVideoURLs(_ urls: [String]) -> (primary: String, fallback: String?) {
    guard let first = urls.first(where: { !$0.isEmpty }) else { return ("", nil) }
    if first.contains("playwm") {
        return (first.replacingOccurrences(of: "playwm", with: "play"), first)
    }
    return (first, nil)
}

// All Douyin video URL candidates, in try order (build 8): every
// play_addr URL's watermark-free (playwm->play) variant first, then
// every original playwm URL, then download_addr URLs (the ones
// Douyin's own app uses for saving). Deduplicated, empties dropped.
// The extractor used to keep only the first url_list entry, so one
// dead first host meant the whole save failed even when the other
// CDN hosts in the list were fine.
func resolveDouyinVideoCandidates(playURLs: [String], downloadURLs: [String] = []) -> [String] {
    var out: [String] = []
    func add(_ url: String) {
        if !url.isEmpty && !out.contains(url) { out.append(url) }
    }
    for url in playURLs {
        add(url.contains("playwm") ? url.replacingOccurrences(of: "playwm", with: "play") : url)
    }
    for url in playURLs { add(url) }
    for url in downloadURLs { add(url) }
    return out
}

// Extract the first http(s) URL from pasted share text. Trailing Chinese
// punctuation and closing brackets that come from the share text are cut.
func extractFirstURL(from text: String) -> String? {
    let pattern = "https?://[^\\s\"'<>\\u3002\\uFF0C\\u3001\\uFF1B\\uFF09\\u3011\\u3010]+"
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
    var url = String(text[Range(match.range, in: text)!])
    while let last = url.last, ".,;:!?)]》」』".contains(last) { url.removeLast() }
    return url.isEmpty ? nil : url
}

// Extract the 24-hex note id from /explore/<id> or /discovery/item/<id>.
func extractNoteID(from urlString: String) -> String? {
    let pattern = "(?:/explore/|/discovery/item/)([0-9a-fA-F]{24})"
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
    let range = NSRange(urlString.startIndex..., in: urlString)
    guard let match = regex.firstMatch(in: urlString, options: [], range: range),
          let idRange = Range(match.range(at: 1), in: urlString) else { return nil }
    return String(urlString[idRange])
}

func queryValue(_ name: String, from urlString: String) -> String? {
    guard let url = URL(string: urlString),
          let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
    return items.first(where: { $0.name == name })?.value
}

func buildPageURL(noteID: String, token: String?) -> String {
    if let token = token, !token.isEmpty {
        return "https://www.xiaohongshu.com/explore/\(noteID)?xsec_token=\(token)&xsec_source=pc_feed"
    }
    return "https://www.xiaohongshu.com/explore/\(noteID)?xsec_source=pc_feed"
}

// fileId is valid when it only uses URL-safe chars and has no "..".
// "notes_pre_post/<token>" is allowed (it contains a slash).
func isValidFileID(_ fileId: String) -> Bool {
    guard !fileId.isEmpty, !fileId.contains("..") else { return false }
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-/")
    return fileId.unicodeScalars.allSatisfy { allowed.contains($0) }
}

// Last path component of a URL string, query and fragment stripped.
func lastPathComponent(of urlString: String) -> String {
    var s = urlString
    if let q = s.firstIndex(of: "?") { s = String(s[..<q]) }
    if let f = s.firstIndex(of: "#") { s = String(s[..<f]) }
    while s.hasSuffix("/") { s.removeLast() }
    guard let slash = s.lastIndex(of: "/") else { return s }
    return String(s[s.index(after: slash)...])
}

// Image URL resolution (exact spec):
// 1. valid fileId -> bare https://sns-img-bd.xhscdn.com/<fileId>
// 2. else token from urlDefault/url when the host is xhscdn.com:
//    last path component (webpic paths are /<ts>/<hash>/<fileId>)
//    -> same bare URL. 3. else urlDefault directly.
func resolveImageURLs(fileId: String, urlDefault: String, url: String) -> (primary: String, thumb: String) {
    var primary = ""
    if isValidFileID(fileId) {
        primary = "https://sns-img-bd.xhscdn.com/" + fileId
    } else {
        for candidate in [urlDefault, url] {
            guard !candidate.isEmpty, candidate.contains("xhscdn.com") else { continue }
            let token = lastPathComponent(of: candidate)
            if !token.isEmpty {
                primary = "https://sns-img-bd.xhscdn.com/" + token
                break
            }
        }
        if primary.isEmpty { primary = urlDefault }
    }
    let thumb: String
    if primary.hasPrefix("https://sns-img-bd.xhscdn.com/") && !primary.contains("?") {
        thumb = primary + "?imageView2/2/w/400/format/jpg"
    } else {
        thumb = urlDefault.isEmpty ? primary : urlDefault
    }
    return (primary, thumb)
}

// Recursively collect every "masterUrl" string from a media dict.
func collectMasterURLs(from value: Any, into out: inout [String]) {
    if let dict = value as? [String: Any] {
        for (key, v) in dict {
            if key == "masterUrl", let s = v as? String, !s.isEmpty { out.append(s) }
            collectMasterURLs(from: v, into: &out)
        }
    } else if let arr = value as? [Any] {
        for v in arr { collectMasterURLs(from: v, into: &out) }
    }
}

// Prefer h264, then h265, then av1, then any masterUrl.
func preferMasterURL(_ urls: [String]) -> String? {
    for codec in ["h264", "h265", "av1"] {
        if let hit = urls.first(where: { $0.lowercased().contains(codec) }) { return hit }
    }
    return urls.first
}

// Video URL resolution: originVideoKey is PRIMARY, masterUrl is fallback.
func resolveVideoURLs(originVideoKey: String, mediaDict: [String: Any]?, mediaV2String: String?) -> (primary: String, fallback: String?) {
    var masterURLs: [String] = []
    if let d = mediaDict { collectMasterURLs(from: d, into: &masterURLs) }
    if masterURLs.isEmpty, let s = mediaV2String, !s.isEmpty,
       let data = s.data(using: .utf8),
       let parsed = try? JSONSerialization.jsonObject(with: data, options: []) {
        collectMasterURLs(from: parsed, into: &masterURLs)
    }
    let bestMaster = preferMasterURL(masterURLs)
    if !originVideoKey.isEmpty {
        return ("https://sns-video-bd.xhscdn.com/" + originVideoKey, bestMaster)
    }
    return (bestMaster ?? "", nil)
}

// MARK: - Douyin helpers

// Find the aweme detail dict inside a parsed RENDER_DATA / _ROUTER_DATA /
// _SSR_HYDRATED_DATA root object. Known shapes:
// - root["videoInfoRes"]["item_list"][0]
// - root["app"]["videoInfoRes"]["item_list"][0]
// - root["loaderData"][<video_<id>/page>]["videoInfoRes"]["item_list"][0]
// - root["aweme"]["detail"]
// - root["item_list"][0]
func douyinItem(from root: [String: Any]) -> [String: Any]? {
    func itemListFirst(_ dict: [String: Any]) -> [String: Any]? {
        guard let list = dict["item_list"] as? [[String: Any]], let first = list.first else { return nil }
        return first
    }
    if let res = root["videoInfoRes"] as? [String: Any], let item = itemListFirst(res) { return item }
    if let app = root["app"] as? [String: Any],
       let res = app["videoInfoRes"] as? [String: Any], let item = itemListFirst(res) { return item }
    if let loader = root["loaderData"] as? [String: Any] {
        for (_, v) in loader {
            if let page = v as? [String: Any],
               let res = page["videoInfoRes"] as? [String: Any],
               let item = itemListFirst(res) { return item }
        }
    }
    if let aweme = root["aweme"] as? [String: Any],
       let detail = aweme["detail"] as? [String: Any] { return detail }
    return itemListFirst(root)
}

// First url_list entry of a Douyin media object ({url_list: [...]}).
func douyinFirstURL(_ obj: Any?) -> String {
    guard let dict = obj as? [String: Any],
          let list = dict["url_list"] as? [String], let first = list.first else { return "" }
    return first
}

// Normalise one raw Douyin aweme detail dict into the same shape the
// JS extractor returns: title / author / type / video{playAddrUrls,
// coverUrl, duration(seconds)} / images[{url}]. Cover is taken from
// video.cover, falling back to video.origin_cover then
// video.dynamic_cover — never from a global "origincover" search (that
// hits avatars and BGM art). Douyin durations are milliseconds.
func normalizeDouyinItem(_ item: [String: Any]) -> [String: Any] {
    var out: [String: Any] = [:]
    out["title"] = item["desc"] as? String ?? ""
    if let a = item["author"] as? [String: Any] { out["author"] = a["nickname"] as? String ?? "" }
    var images: [[String: String]] = []
    if let list = item["images"] as? [[String: Any]] {
        for im in list {
            let u = douyinFirstURL(im)
            if !u.isEmpty { images.append(["url": u]) }
        }
    }
    out["images"] = images
    if let video = item["video"] as? [String: Any] {
        var playURLs: [String] = []
        if let playAddr = video["play_addr"] as? [String: Any],
           let list = playAddr["url_list"] as? [String] { playURLs = list }
        // download_addr is the URL Douyin's own app uses for saving;
        // it is a separate source from play_addr and is tried after it.
        var downloadURLs: [String] = []
        if let downloadAddr = video["download_addr"] as? [String: Any],
           let list = downloadAddr["url_list"] as? [String] { downloadURLs = list }
        var duration = video["duration"] as? Double ?? 0
        if duration == 0, let d = video["duration"] as? Int { duration = Double(d) }
        if duration > 1000 { duration /= 1000 }
        var cover = douyinFirstURL(video["cover"])
        if cover.isEmpty { cover = douyinFirstURL(video["origin_cover"]) }
        if cover.isEmpty { cover = douyinFirstURL(video["dynamic_cover"]) }
        out["video"] = ["playAddrUrls": playURLs, "downloadAddrUrls": downloadURLs, "coverUrl": cover, "duration": duration]
        out["type"] = playURLs.isEmpty ? (images.isEmpty ? "" : "image") : "video"
    } else {
        out["type"] = images.isEmpty ? "" : "image"
    }
    // Music / audio (build 12, DKTool audio feature): Douyin items
    // carry music.play_url.url_list — the direct audio stream.
    if let music = item["music"] as? [String: Any] {
        var audioURLs: [String] = []
        if let playURL = music["play_url"] as? [String: Any],
           let list = playURL["url_list"] as? [String] { audioURLs = list }
        out["audioUrls"] = audioURLs
        out["audioTitle"] = music["title"] as? String ?? music["name"] as? String ?? ""
    }
    return out
}

// Convert one normalised Douyin note dict (JS extractor output or
// normalizeDouyinItem output) into media items. Video notes carry
// video.playAddrUrls; image notes carry images[].url. A video item is
// only added when a playable URL exists.
func douyinNormalizedToItems(_ dict: [String: Any]) -> (items: [MediaItem], title: String, author: String, isVideo: Bool)? {
    let title = dict["title"] as? String ?? ""
    let author = dict["author"] as? String ?? ""
    var out: [MediaItem] = []
    var isVideo = false
    if let images = dict["images"] as? [[String: Any]] {
        for (i, im) in images.enumerated() {
            let url = im["url"] as? String ?? ""
            if url.isEmpty { continue }
            out.append(MediaItem(id: "dy-img-\(i)", kind: "image", primaryURL: url, fallbackURL: nil, thumbURL: url, duration: 0, platform: "douyin"))
        }
    }
    if let video = dict["video"] as? [String: Any] {
        let playURLs = video["playAddrUrls"] as? [String] ?? []
        let downloadURLs = video["downloadAddrUrls"] as? [String] ?? []
        var candidates = resolveDouyinVideoCandidates(playURLs: playURLs, downloadURLs: downloadURLs)
        for q in douyinQualityCandidates(playURLs: playURLs) where !candidates.contains(q) { candidates.append(q) }
        let resolved = resolveDouyinVideoURLs(playURLs)
        if !resolved.primary.isEmpty {
            isVideo = true
            var duration = video["duration"] as? Double ?? 0
            if duration == 0, let d = video["duration"] as? Int { duration = Double(d) }
            if duration > 1000 { duration /= 1000 }
            let cover = video["coverUrl"] as? String ?? ""
            var thumb = cover
            if thumb.isEmpty, let first = out.first { thumb = first.thumbURL }
            let audioURLs = dict["audioUrls"] as? [String] ?? []
            let audioTitle = dict["audioTitle"] as? String ?? ""
            out.append(MediaItem(id: "dy-video-0", kind: "video", primaryURL: resolved.primary, fallbackURL: resolved.fallback, thumbURL: thumb, duration: duration, platform: "douyin", videoURLs: candidates, audioURLs: audioURLs, audioTitle: audioTitle, qualityURLs: douyinQualityURLMap(playURLs: playURLs + candidates)))
        }
    }
    if out.isEmpty { return nil }
    return (out, title, author, isVideo)
}


// Convert one normalised Kuaishou dict (JS extractor output) into
// media items (build 12). Video: videoUrl. Images: images[].url
// (atlas posts and single-image posts). Audio URLs from the post's
// music info ride along on every item so the audio button works
// for image posts with music too (DKTool does the same).
func kuaishouNormalizedToItems(_ dict: [String: Any]) -> (items: [MediaItem], title: String, author: String, isVideo: Bool)? {
    let title = dict["title"] as? String ?? ""
    let author = dict["author"] as? String ?? ""
    let audioURLs = dict["audioUrls"] as? [String] ?? []
    let audioTitle = dict["audioTitle"] as? String ?? ""
    var out: [MediaItem] = []
    var isVideo = false
    if let images = dict["images"] as? [[String: Any]] {
        for (i, im) in images.enumerated() {
            let url = im["url"] as? String ?? ""
            if url.isEmpty { continue }
            out.append(MediaItem(id: "ks-img-\(i)", kind: "image", primaryURL: url, fallbackURL: nil, thumbURL: url, duration: 0, platform: "kuaishou", audioURLs: audioURLs, audioTitle: audioTitle))
        }
    }
    let videoURL = dict["videoUrl"] as? String ?? ""
    if !videoURL.isEmpty {
        isVideo = true
        let thumb = out.first?.thumbURL ?? ""
        out.append(MediaItem(id: "ks-video-0", kind: "video", primaryURL: videoURL, fallbackURL: nil, thumbURL: thumb, duration: 0, platform: "kuaishou", videoURLs: [videoURL], audioURLs: audioURLs, audioTitle: audioTitle))
    }
    if out.isEmpty { return nil }
    return (out, title, author, isVideo)
}

// Clean a window.__INITIAL_STATE__ JSON blob for the HTML fallback:
// "new Map([])" -> "[]", ":undefined" -> ":null".
func cleanInitialStateJSON(_ raw: String) -> String {
    return raw.replacingOccurrences(of: "new Map([])", with: "[]")
        .replacingOccurrences(of: ":undefined", with: ":null")
}

// MARK: - Thumbnail cell

class MediaCell: UICollectionViewCell {
    let imageView = UIImageView()
    let checkView = UILabel()
    let badgeView = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = UIColor(white: 0.93, alpha: 1)
        contentView.layer.cornerRadius = 8
        contentView.clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(imageView)
        checkView.text = "✓"
        checkView.textAlignment = .center
        checkView.textColor = .white
        checkView.backgroundColor = UIColor(red: 200.0 / 255.0, green: 32.0 / 255.0, blue: 58.0 / 255.0, alpha: 1)
        checkView.layer.cornerRadius = 11
        checkView.clipsToBounds = true
        checkView.font = .boldSystemFont(ofSize: 14)
        checkView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(checkView)
        badgeView.textColor = .white
        badgeView.backgroundColor = UIColor(white: 0, alpha: 0.6)
        badgeView.font = .systemFont(ofSize: 11)
        badgeView.layer.cornerRadius = 4
        badgeView.clipsToBounds = true
        badgeView.textAlignment = .center
        badgeView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(badgeView)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            checkView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            checkView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -6),
            checkView.widthAnchor.constraint(equalToConstant: 22),
            checkView.heightAnchor.constraint(equalToConstant: 22),
            badgeView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 6),
            badgeView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
            badgeView.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(item: MediaItem, image: UIImage?, selected: Bool) {
        imageView.image = image
        checkView.isHidden = !selected
        contentView.layer.borderWidth = selected ? 2 : 0
        contentView.layer.borderColor = UIColor(red: 200.0 / 255.0, green: 32.0 / 255.0, blue: 58.0 / 255.0, alpha: 1).cgColor
        var badge = item.kind == "video" ? "视频" : "图片"
        if item.kind == "video", item.duration > 0 {
            let s = Int(item.duration)
            badge += " \(s / 60):\(String(format: "%02d", s % 60))"
        }
        badgeView.text = " " + badge + " "
    }
}

// Dashed-border empty-state box from the design screenshot. A plain
// CALayer border cannot dash, so the outline is a CAShapeLayer whose path
// follows the view's bounds.
class DashedBorderView: UIView {
    private let shape = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        shape.fillColor = UIColor.clear.cgColor
        shape.strokeColor = UIColor(red: 0.78, green: 0.78, blue: 0.80, alpha: 1).cgColor
        shape.lineWidth = 1.5
        shape.lineDashPattern = [6, 4]
        layer.addSublayer(shape)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        shape.frame = bounds
        shape.path = UIBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), cornerRadius: 24).cgPath
    }
}

// MARK: - WebView video download (build 6)
//
// Douyin's CDN answers URLSession with a ~40 KB error/verification
// page (HTTP 200, not an MP4) even with the right headers and the
// page's cookies — build 5 proved both. The remaining path that works
// like the browser is the WebView itself: it holds the page session
// and fetches the video as the browser would. This downloader loads
// the video URL in a second hidden WKWebView (same website data store
// as the parse webView, so cookies carry over), then fetches the bytes
// from the page's own JavaScript context and streams them back in
// ~2 MB base64 chunks. The parse webView is never navigated away from
// its page, and this downloader has its own navigation delegate, so
// the parse flow is untouched.

final class WebViewVideoDownloader: NSObject, WKNavigationDelegate {
    // JS run in the download webView after the video URL loads: fetch
    // the video from the page's own context (same-origin now, since the
    // page IS the video host) with credentials included, then split the
    // bytes into ~2 MB base64 chunks in window.__dlChunks, with
    // window.__dlTotal (byte count), window.__dlDone (fetch finished)
    // and window.__dlError (set when the fetch fails, with HTTP status).
    // Written as a Swift multiline string; the JS itself uses no
    // backslash-paren sequences, so no interpolation clash.
    static let fetchJS = """
    (function(){
      try {
        var url = location.href;
        var v = document.querySelector('video');
        if (v && v.currentSrc) url = v.currentSrc;
        window.__dlChunks = [];
        window.__dlTotal = 0;
        window.__dlDone = false;
        window.__dlError = '';
        if (!url) { window.__dlError = 'no_url'; window.__dlDone = true; return 'no_url'; }
        fetch(url, {credentials: 'include'}).then(function(r){
          if (!r.ok) { window.__dlError = 'http_' + r.status; window.__dlDone = true; return null; }
          return r.arrayBuffer();
        }).then(function(buf){
          if (buf == null) return;
          window.__dlTotal = buf.byteLength;
          var bytes = new Uint8Array(buf);
          var CHUNK = 2 * 1024 * 1024;
          for (var i = 0; i < bytes.length; i += CHUNK) {
            var part = bytes.subarray(i, Math.min(i + CHUNK, bytes.length));
            var bin = '';
            for (var j = 0; j < part.length; j += 0x8000) {
              bin += String.fromCharCode.apply(null, part.subarray(j, Math.min(j + 0x8000, part.length)));
            }
            window.__dlChunks.push(btoa(bin));
          }
          window.__dlDone = true;
        }).catch(function(e){
          window.__dlError = 'fetch_' + String(e && e.message || e);
          window.__dlDone = true;
        });
        return 'started';
      } catch (e) {
        window.__dlError = 'js_' + String(e);
        window.__dlDone = true;
        return 'error';
      }
    })();
    """

    // Chunk size the JS splits the video into (must match fetchJS).
    private let chunkSize = 2 * 1024 * 1024
    // Refuse videos over 500 MB: base64 chunking a file that big would
    // take far too long and use far too much memory on a phone.
    private let maxBytes = 500 * 1024 * 1024
    // 90 seconds (build 15): the old 5-minute wait ran silently
    // after the URLSession candidates and froze the save status.
    private let timeoutSeconds: TimeInterval = 90

    private var webView: WKWebView?
    private var completion: ((URL?, String?) -> Void)?
    private var finished = false
    private var timeoutWorkItem: DispatchWorkItem?
    private var pollTimer: Timer?
    var progress: ((Double) -> Void)?
    private var expectedChunks = 0
    private var nextChunk = 0
    private var totalBytes = 0
    private var data = Data()

    // Load the video URL in a second hidden WKWebView that shares the
    // parse webView's data store (cookies carry over), then fetch the
    // bytes from the page's JavaScript context. All callbacks run on
    // the main thread; completion is called exactly once.
    func download(urlString: String, platform: String, from parseWebView: WKWebView, in parentView: UIView, completion: @escaping (URL?, String?) -> Void) {
        // WKWebView and UIView work must run on the main thread. The
        // caller is reached from a URLSession completion handler, which
        // runs on a background queue — creating the webView there
        // crashed the app on save in build 6. Bounce to main first.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.download(urlString: urlString, platform: platform, from: parseWebView, in: parentView, completion: completion)
            }
            return
        }
        guard let url = URL(string: urlString), !urlString.isEmpty else {
            completion(nil, "视频下载失败（浏览器内下载也失败：链接无效）。")
            return
        }
        self.completion = completion
        let config = WKWebViewConfiguration()
        config.websiteDataStore = parseWebView.configuration.websiteDataStore
        config.mediaTypesRequiringUserActionForPlayback = .all
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        wv.customUserAgent = xhsDesktopUA
        wv.navigationDelegate = self
        wv.alpha = 0
        parentView.addSubview(wv)
        self.webView = wv
        var request = URLRequest(url: url)
        request.setValue(xhsDesktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue(platform == "douyin" ? douyinReferer : (platform == "kuaishou" ? kuaishouReferer : (platform == "wechat" ? wechatReferer : xhsReferer)), forHTTPHeaderField: "Referer")
        request.timeoutInterval = 60
        wv.load(request)
        let item = DispatchWorkItem { [weak self] in self?.fail("视频下载失败（浏览器内下载也失败：超时）。") }
        timeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: item)
    }

    // The video URL loaded: run the fetch script, then poll for the
    // chunks until the fetch reports done (or an error).
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !finished, webView === self.webView else { return }
        webView.evaluateJavaScript(Self.fetchJS) { [weak self] _, error in
            guard let self = self, !self.finished else { return }
            // No JavaScript context at all (a bare media document):
            // polling would wait out the whole timeout, so fail fast.
            if error != nil {
                self.fail("视频下载失败（浏览器内下载也失败：页面脚本不可用）。")
                return
            }
            self.pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        }
    }

    // A failed load (network error, blocked URL) can surface here or
    // as a provisional failure; either way the WebView path is done.
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !finished, webView === self.webView else { return }
        fail("视频下载失败（浏览器内下载也失败：页面加载失败）。")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !finished, webView === self.webView else { return }
        fail("视频下载失败（浏览器内下载也失败：页面加载失败）。")
    }

    // Poll the page for the fetch state: an error, an oversize total,
    // or done with all chunks present. The fetch sets __dlTotal only
    // after the bytes arrive and __dlDone only after every chunk is
    // pushed, so "done" means the chunk array is complete.
    private func poll() {
        guard !finished, let wv = webView else { return }
        wv.evaluateJavaScript("JSON.stringify({done: !!window.__dlDone, err: (window.__dlError || ''), total: (window.__dlTotal || 0), chunks: (window.__dlChunks ? window.__dlChunks.length : 0)})") { [weak self] result, _ in
            guard let self = self, !self.finished else { return }
            guard let s = result as? String,
                  let d = s.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d, options: []),
                  let dict = obj as? [String: Any] else { return }
            let err = dict["err"] as? String ?? ""
            if !err.isEmpty {
                self.fail("视频下载失败（浏览器内下载也失败：\(err)）。")
                return
            }
            let total = dict["total"] as? Int ?? 0
            if total > self.maxBytes {
                self.fail("视频下载失败（浏览器内下载也失败：文件过大）。")
                return
            }
            guard dict["done"] as? Bool == true else { return }
            self.totalBytes = total
            self.expectedChunks = dict["chunks"] as? Int ?? 0
            self.pollTimer?.invalidate()
            self.pollTimer = nil
            self.readNextChunk()
        }
    }

    // Read one chunk at a time: decode its base64 into the buffer,
    // then clear the chunk string in the page so the base64 and the
    // assembled Data are not held in memory twice longer than needed.
    private func readNextChunk() {
        guard !finished else { return }
        if nextChunk >= expectedChunks {
            finishWithData()
            return
        }
        guard let wv = webView else {
            fail("视频下载失败（浏览器内下载也失败：读取失败）。")
            return
        }
        let i = nextChunk
        wv.evaluateJavaScript("window.__dlChunks[\(i)] || ''") { [weak self] result, _ in
            guard let self = self, !self.finished else { return }
            guard let b64 = result as? String, !b64.isEmpty, let bytes = Data(base64Encoded: b64) else {
                self.fail("视频下载失败（浏览器内下载也失败：读取失败）。")
                return
            }
            self.data.append(bytes)
            wv.evaluateJavaScript("window.__dlChunks[\(i)] = '';")
            self.nextChunk += 1
            if self.expectedChunks > 0 { self.progress?(Double(self.nextChunk) / Double(self.expectedChunks)) }
            self.readNextChunk()
        }
    }

    // All chunks read: the assembled bytes must really be an MP4
    // before they are written out, same check as the URLSession path.
    private func finishWithData() {
        guard !finished else { return }
        guard isValidMP4Data(data) else {
            fail("视频下载失败（浏览器内下载也失败：文件不是视频，仅 \(byteCountText(data.count))\(contentPreviewText(data))）。")
            return
        }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp4")
        do {
            try data.write(to: dest)
        } catch {
            fail("视频下载失败（浏览器内下载也失败：无法保存文件）。")
            return
        }
        finish(fileURL: dest)
    }

    private func fail(_ reason: String) {
        guard !finished else { return }
        finished = true
        cleanup()
        completion?(nil, reason)
        completion = nil
    }

    private func finish(fileURL: URL) {
        guard !finished else { return }
        finished = true
        cleanup()
        completion?(fileURL, nil)
        completion = nil
    }

    private func cleanup() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        pollTimer?.invalidate()
        pollTimer = nil
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.removeFromSuperview()
        }
        webView = nil
        data = Data()
    }
}

// WKDownload video download (build 8): final fallback after the
// URLSession candidates and the JS-fetch WebView path both fail.
// WebKit's own downloader is a genuinely different transport from
// JS fetch — the same stack that would play the video in a browser.
// Main thread only (build-7 rule); completion is called exactly once.
final class WebViewVideoWKDownloader: NSObject, WKNavigationDelegate, WKDownloadDelegate {
    // A large drama episode through WebKit's loader is slow; 5 minutes.
    private let timeoutSeconds: TimeInterval = 90

    private var webView: WKWebView?
    private var completion: ((URL?, String?) -> Void)?
    private var finished = false
    private var timeoutWorkItem: DispatchWorkItem?
    private var dest: URL?
    var progress: ((Double) -> Void)?

    // Load the video URL in a second hidden WKWebView that shares the
    // parse webView's data store (cookies carry over), and turn the
    // navigation into a WebKit download instead of a media page.
    func download(urlString: String, platform: String, from parseWebView: WKWebView, in parentView: UIView, completion: @escaping (URL?, String?) -> Void) {
        // WKWebView and UIView work must run on the main thread. The
        // caller is reached from a URLSession completion handler, which
        // runs on a background queue — creating the webView there
        // crashed the app on save in build 6. Bounce to main first.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.download(urlString: urlString, platform: platform, from: parseWebView, in: parentView, completion: completion)
            }
            return
        }
        guard let url = URL(string: urlString), !urlString.isEmpty else {
            completion(nil, "视频下载失败（浏览器下载失败：链接无效）。")
            return
        }
        self.completion = completion
        let config = WKWebViewConfiguration()
        config.websiteDataStore = parseWebView.configuration.websiteDataStore
        config.mediaTypesRequiringUserActionForPlayback = .all
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        wv.customUserAgent = xhsDesktopUA
        wv.navigationDelegate = self
        wv.alpha = 0
        parentView.addSubview(wv)
        self.webView = wv
        var request = URLRequest(url: url)
        request.setValue(xhsDesktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue(platform == "douyin" ? douyinReferer : (platform == "kuaishou" ? kuaishouReferer : (platform == "wechat" ? wechatReferer : xhsReferer)), forHTTPHeaderField: "Referer")
        request.timeoutInterval = 60
        wv.load(request)
        let item = DispatchWorkItem { [weak self] in self?.fail("视频下载失败（浏览器下载失败：超时）。") }
        timeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: item)
    }

    // The video navigation must become a download, not a media page.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !finished, webView === self.webView else { decisionHandler(.cancel); return }
        decisionHandler(.download)
    }

    // The navigation became a download: remember the destination so
    // didFinish can validate the file, and take the download over.
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        guard !finished, webView === self.webView else { return }
        download.delegate = self
        dest = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp4")
    }

    // Destination decision (build-8 fix): in the iOS 26 SDK this
    // protocol method requires the completion handler to be
    // @MainActor @Sendable — the plain (URL?) -> Void signature the
    // first build-8 code used does not conform, so run #8 failed.
    // The method is @MainActor so the @MainActor closure can be
    // called directly. Only this one variant may exist: the async
    // form is the compiler's synthesized alternative of the same
    // requirement, and implementing both makes them collide on the
    // same Objective-C selector (run #9 failed on exactly that).
    @MainActor
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        guard !finished else { completionHandler(nil); return }
        completionHandler(dest)
    }

    // The download finished: the file must really be an MP4 before
    // it is handed to Photos, same check as the other paths.
    // (Build-8 fix: the first code wrote this as
    // webView(_:download:didFinish:), which is not a
    // WKDownloadDelegate method at all, so it would never have been
    // called; the real method is downloadDidFinish.)
    // Download fraction for the save progress % (build 17). When
    // the server does not report a total size, report the bytes
    // written as a negative MB value so the UI can show MB
    // instead of a % (build 19).
    func download(_ download: WKDownload, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard !finished else { return }
        if totalBytesExpectedToWrite > 0 {
            progress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        } else if totalBytesWritten > 0 {
            progress?(-Double(totalBytesWritten) / 1048576.0)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard !finished else { return }
        guard let dest = dest, isValidMP4(dest) else {
            let size = dest.map { fileSizeText($0) } ?? "未知大小"
            let preview = dest.map { contentPreviewText($0) } ?? ""
            if let dest = dest { try? FileManager.default.removeItem(at: dest) }
            fail("视频下载失败（浏览器下载失败：文件不是视频，仅 \(size)\(preview)）。")
            return
        }
        finish(fileURL: dest)
    }

    // (Build-8 fix: same naming mistake as didFinish — the real
    // method is download(_:didFailWithError:resumeData:), with no
    // webView: label.)
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard !finished else { return }
        fail("视频下载失败（浏览器下载失败，错误 \((error as NSError).code)）。")
    }

    // A failed load (network error, blocked URL) can surface here or
    // as a provisional failure; either way the WKDownload path is done.
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !finished, webView === self.webView else { return }
        fail("视频下载失败（浏览器下载失败：页面加载失败）。")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !finished, webView === self.webView else { return }
        fail("视频下载失败（浏览器下载失败：页面加载失败）。")
    }

    private func fail(_ reason: String) {
        guard !finished else { return }
        finished = true
        cleanup()
        completion?(nil, reason)
        completion = nil
    }

    private func finish(fileURL: URL) {
        guard !finished else { return }
        finished = true
        cleanup()
        completion?(fileURL, nil)
        completion = nil
    }

    private func cleanup() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.removeFromSuperview()
        }
        webView = nil
    }
}

// MARK: - Main view controller

class DownloaderViewController: UIViewController, WKNavigationDelegate, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UITextViewDelegate {
    // Accent red sampled from the design screenshot's 解析下载 button.
    let accentRed = UIColor(red: 200.0 / 255.0, green: 32.0 / 255.0, blue: 58.0 / 255.0, alpha: 1)
    // Page / card / control colors from the same screenshot (#F6F6F8 page,
    // white card, #E5E4EA disabled-save gray), with dark-mode variants.
    let pageBackground = UIColor { t in t.userInterfaceStyle == .dark ? UIColor(white: 0.11, alpha: 1) : UIColor(red: 246.0 / 255.0, green: 246.0 / 255.0, blue: 248.0 / 255.0, alpha: 1) }
    let cardBackground = UIColor { t in t.userInterfaceStyle == .dark ? UIColor(white: 0.17, alpha: 1) : .white }
    let saveGray = UIColor { t in t.userInterfaceStyle == .dark ? UIColor(white: 0.23, alpha: 1) : UIColor(red: 229.0 / 255.0, green: 228.0 / 255.0, blue: 234.0 / 255.0, alpha: 1) }
    let saveDisabledText = UIColor { t in t.userInterfaceStyle == .dark ? UIColor(white: 0.78, alpha: 1) : UIColor(red: 85.0 / 255.0, green: 85.0 / 255.0, blue: 90.0 / 255.0, alpha: 1) }
    let clearGray = UIColor { t in t.userInterfaceStyle == .dark ? UIColor(white: 0.78, alpha: 1) : UIColor(red: 74.0 / 255.0, green: 74.0 / 255.0, blue: 78.0 / 255.0, alpha: 1) }
    let dividerColor = UIColor { t in t.userInterfaceStyle == .dark ? UIColor(white: 0.22, alpha: 1) : UIColor(red: 232.0 / 255.0, green: 232.0 / 255.0, blue: 236.0 / 255.0, alpha: 1) }

    var linkTextView: UITextView!
    var statusLabel: UILabel!
    var saveProgressView: UIProgressView!
    var infoLabel: UILabel!
    var parseButton: UIButton!
    var saveButton: UIButton!
    var audioButton: UIButton!
    var qualityControl: UISegmentedControl!
    var qualityRow: UIStackView!
    var platformControl: UISegmentedControl!
    var selectAllButton: UIButton!
    var openNoteButton: UIButton!
    var collectionView: UICollectionView!
    var webView: WKWebView!
    var videoDownloader: WebViewVideoDownloader?
    var videoWKDownloader: WebViewVideoWKDownloader?
    var webTimeout: Timer?
    var webDone = false

    var items: [MediaItem] = []
    var selectedIDs = Set<String>()
    var currentNote: NoteInfo?
    var currentPlatform: SharePlatform = .xiaohongshu
    var currentPlatformLabel = "小红书"
    var thumbCache = NSCache<NSString, UIImage>()
    var isParsing = false
    var placeholderLabel: UILabel!
    var emptyStateView: UIView!
    var infoRow: UIStackView!

    var collectionHeightConstraint: NSLayoutConstraint!
    var scrollView: UIScrollView!
    var lastGridWidth: CGFloat = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = pageBackground
        setupUI()
        setupHiddenWebView()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = view.bounds.width
        if w != lastGridWidth {
            lastGridWidth = w
            updateCollectionHeight()
        }
    }

    // MARK: - Buttons

    // Plain text button (清空 / 粘贴 / 全选 / 打开原笔记): no background,
    // just colored bold text, as in the design screenshot.
    func makeTextButton(title: String, color: UIColor) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(title, for: .normal)
        b.titleLabel?.font = .boldSystemFont(ofSize: 19)
        b.setTitleColor(color, for: .normal)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    // Big button shell: just the system button itself, no custom backing
    // layer (build 10, user asked for native Apple UI buttons). On iOS 26+
    // the button is a true system Liquid Glass button: prominent glass
    // (filled, tinted via baseBackgroundColor) for the primary action,
    // clear glass for the secondary one. Below iOS 26 it falls back to a
    // plain solid button of the same frame and tint.
    func makeGlassButton(title: String) -> (container: UIView, button: UIButton) {
        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(button)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: container.topAnchor),
            button.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            button.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            container.heightAnchor.constraint(equalToConstant: 64),
        ])
        return (container, button)
    }

    func applyGlass(_ button: UIButton, title: String, foreground: UIColor, background: UIColor, prominent: Bool) {
        if #available(iOS 26.0, *) {
            var config = prominent ? UIButton.Configuration.prominentGlass() : UIButton.Configuration.glass()
            config.title = title
            config.baseForegroundColor = foreground
            config.baseBackgroundColor = background
            config.cornerStyle = .capsule
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var attrs = incoming
                attrs.font = .boldSystemFont(ofSize: 20)
                return attrs
            }
            button.configuration = config
            button.backgroundColor = .clear
        } else {
            button.configuration = nil
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .boldSystemFont(ofSize: 20)
            button.setTitleColor(foreground, for: .normal)
            button.backgroundColor = background
            button.layer.cornerRadius = 20
            button.clipsToBounds = true
        }
    }

    // Sets a big button's style: native glass on iOS 26+ (prominent =
    // filled tinted glass, otherwise clear glass), solid fallback below.
    func styleBigButton(_ button: UIButton, tint: UIColor, foreground: UIColor, title: String, prominent: Bool) {
        applyGlass(button, title: title, foreground: foreground, background: tint, prominent: prominent)
    }

    func setupUI() {
        let scrollView = UIScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        self.scrollView = scrollView

        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        // 1. Big title: the app's new name.
        let titleLabel = UILabel()
        titleLabel.text = "Professional Tool"
        titleLabel.font = .boldSystemFont(ofSize: 32)
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.75
        stack.addArrangedSubview(titleLabel)
        stack.setCustomSpacing(6, after: titleLabel)

        // 2. Subtitle.
        let subtitleLabel = UILabel()
        subtitleLabel.text = "粘贴分享链接，解析后保存到相册"
        subtitleLabel.font = .systemFont(ofSize: 17)
        subtitleLabel.textColor = .secondaryLabel
        stack.addArrangedSubview(subtitleLabel)
        stack.setCustomSpacing(20, after: subtitleLabel)

        // 3. White input card: text view + divider + 清空 / 粘贴 row.
        let cardView = UIView()
        cardView.backgroundColor = cardBackground
        cardView.layer.cornerRadius = 24
        cardView.layer.shadowColor = UIColor.black.cgColor
        cardView.layer.shadowOpacity = 0.06
        cardView.layer.shadowOffset = CGSize(width: 0, height: 2)
        cardView.layer.shadowRadius = 10
        cardView.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(cardView)

        linkTextView = UITextView()
        linkTextView.delegate = self
        // Paste-only input (build 14, user request): the box cannot
        // be typed into or edited; links come in via the 粘贴 button
        // (programmatic text set still works) and leave via 清空.
        linkTextView.isEditable = false
        linkTextView.font = .systemFont(ofSize: 19)
        linkTextView.backgroundColor = .clear
        linkTextView.textContainerInset = UIEdgeInsets(top: 18, left: 16, bottom: 8, right: 16)
        linkTextView.textContainer.lineFragmentPadding = 0
        linkTextView.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(linkTextView)

        placeholderLabel = UILabel()
        placeholderLabel.text = "在这里粘贴小红书、抖音、快手或视频号的分享链接"
        placeholderLabel.font = .systemFont(ofSize: 19)
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(placeholderLabel)

        let divider = UIView()
        divider.backgroundColor = dividerColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(divider)

        let clearButton = makeTextButton(title: "清空", color: clearGray)
        clearButton.addTarget(self, action: #selector(didTapClear), for: .touchUpInside)
        let pasteButton = makeTextButton(title: "粘贴", color: accentRed)
        pasteButton.addTarget(self, action: #selector(didTapPaste), for: .touchUpInside)
        let cardButtonRow = UIStackView(arrangedSubviews: [UIView(), clearButton, pasteButton])
        cardButtonRow.axis = .horizontal
        cardButtonRow.spacing = 28
        cardButtonRow.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(cardButtonRow)

        NSLayoutConstraint.activate([
            cardView.heightAnchor.constraint(equalToConstant: 140),
            linkTextView.topAnchor.constraint(equalTo: cardView.topAnchor),
            linkTextView.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
            linkTextView.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
            linkTextView.bottomAnchor.constraint(equalTo: divider.topAnchor, constant: -8),
            placeholderLabel.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 18),
            placeholderLabel.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 16),
            placeholderLabel.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -16),
            divider.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 16),
            divider.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -16),
            divider.heightAnchor.constraint(equalToConstant: 1),
            divider.bottomAnchor.constraint(equalTo: cardButtonRow.topAnchor),
            cardButtonRow.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 16),
            cardButtonRow.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -12),
            cardButtonRow.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -6),
            cardButtonRow.heightAnchor.constraint(equalToConstant: 44),
        ])

        // 3b. Platform selector (build 16): 自动 keeps URL
        // auto-detect; picking 小红书/抖音/快手 forces that platform's
        // parse route. Native segmented control.
        let platformLabel = UILabel()
        platformLabel.text = "平台"
        platformLabel.font = .systemFont(ofSize: 17)
        platformLabel.textColor = .label
        platformControl = UISegmentedControl(items: ["自动", "小红书", "抖音", "快手", "视频号"])
        platformControl.selectedSegmentIndex = 0
        platformControl.translatesAutoresizingMaskIntoConstraints = false
        let platformRow = UIStackView(arrangedSubviews: [platformLabel, platformControl])
        platformRow.axis = .horizontal
        platformRow.spacing = 12
        platformRow.alignment = .center
        stack.addArrangedSubview(platformRow)
        stack.setCustomSpacing(12, after: platformRow)

        // 4. Big Liquid Glass parse button (untinted glass, build 20).
        let parse = makeGlassButton(title: "解析下载")
        parseButton = parse.button
        parseButton.addTarget(self, action: #selector(didTapParse), for: .touchUpInside)
        styleBigButton(parseButton, tint: .clear, foreground: .label, title: "解析下载", prominent: false)
        stack.addArrangedSubview(parse.container)
        stack.setCustomSpacing(10, after: parse.container)

        // 5. Status line.
        statusLabel = UILabel()
        statusLabel.text = "在小红书、抖音、快手或视频号点分享 → 复制链接，粘贴到上面，再点解析下载。"
        statusLabel.font = .systemFont(ofSize: 16)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        stack.addArrangedSubview(statusLabel)
        // Download progress bar (build 21), shown while saving.
        saveProgressView = UIProgressView(progressViewStyle: .default)
        saveProgressView.progress = 0
        saveProgressView.isHidden = true
        stack.addArrangedSubview(saveProgressView)
        stack.setCustomSpacing(20, after: statusLabel)

        // 6. Note info + open-original-note (only after a successful parse).
        infoLabel = UILabel()
        infoLabel.font = .systemFont(ofSize: 14)
        infoLabel.textColor = .secondaryLabel
        infoLabel.numberOfLines = 0
        openNoteButton = makeTextButton(title: "打开原笔记", color: accentRed)
        openNoteButton.titleLabel?.font = .boldSystemFont(ofSize: 15)
        openNoteButton.addTarget(self, action: #selector(didTapOpenNote), for: .touchUpInside)
        infoRow = UIStackView(arrangedSubviews: [infoLabel, openNoteButton])
        infoRow.axis = .horizontal
        infoRow.spacing = 12
        infoRow.alignment = .center
        infoRow.isHidden = true
        stack.addArrangedSubview(infoRow)
        stack.setCustomSpacing(12, after: infoRow)

        // 7. Section header: 解析结果 + 全选.
        let sectionLabel = UILabel()
        sectionLabel.text = "解析结果"
        sectionLabel.font = .boldSystemFont(ofSize: 24)
        selectAllButton = makeTextButton(title: "全选", color: accentRed)
        selectAllButton.addTarget(self, action: #selector(didTapSelectAll), for: .touchUpInside)
        let headerRow = UIStackView(arrangedSubviews: [sectionLabel, UIView(), selectAllButton])
        headerRow.axis = .horizontal
        headerRow.alignment = .center
        stack.addArrangedSubview(headerRow)
        stack.setCustomSpacing(12, after: headerRow)

        // 8. Empty state (dashed box) — replaced by the grid once parsed.
        emptyStateView = DashedBorderView()
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        let emptyLabel = UILabel()
        emptyLabel.text = "解析成功的图片和视频会显示在这里"
        emptyLabel.font = .systemFont(ofSize: 17)
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(equalTo: emptyStateView.leadingAnchor, constant: 24),
            emptyLabel.trailingAnchor.constraint(equalTo: emptyStateView.trailingAnchor, constant: -24),
            emptyStateView.heightAnchor.constraint(equalToConstant: 230),
        ])
        stack.addArrangedSubview(emptyStateView)
        stack.setCustomSpacing(20, after: emptyStateView)

        // 9. Thumbnail grid (hidden until results exist).
        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 8
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.isScrollEnabled = false
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(MediaCell.self, forCellWithReuseIdentifier: "MediaCell")
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.isHidden = true
        stack.addArrangedSubview(collectionView)
        collectionHeightConstraint = collectionView.heightAnchor.constraint(equalToConstant: 0)
        collectionHeightConstraint.isActive = true
        stack.setCustomSpacing(20, after: collectionView)

        // 10. Big save button (gray glass at 0 selected, red glass once selected).
        let save = makeGlassButton(title: "保存选中到相册 (0)")
        saveButton = save.button
        saveButton.addTarget(self, action: #selector(didTapSave), for: .touchUpInside)
        styleBigButton(saveButton, tint: saveGray, foreground: saveDisabledText, title: "保存选中到相册 (0)", prominent: false)
        stack.addArrangedSubview(save.container)
        stack.setCustomSpacing(12, after: save.container)

        // 10a. Douyin quality picker (build 14): 4K / 1080p / 720p /
        // 360p, shown only when the parsed result has a Douyin video
        // with quality URLs. Native segmented control; the selected
        // quality's aweme URL is tried first when saving.
        let qualityLabel = UILabel()
        qualityLabel.text = "清晰度"
        qualityLabel.font = .systemFont(ofSize: 17)
        qualityLabel.textColor = .label
        qualityControl = UISegmentedControl(items: douyinQualityLabels)
        qualityControl.selectedSegmentIndex = 0
        qualityControl.translatesAutoresizingMaskIntoConstraints = false
        qualityRow = UIStackView(arrangedSubviews: [qualityLabel, qualityControl])
        qualityRow.axis = .horizontal
        qualityRow.spacing = 12
        qualityRow.alignment = .center
        qualityRow.isHidden = true
        stack.addArrangedSubview(qualityRow)
        stack.setCustomSpacing(12, after: qualityRow)

        // 10b. Audio extraction button (build 12, DKTool feature):
        // downloads the selected video's audio — the platform's
        // direct audio URL when one was parsed, otherwise audio
        // extracted from the video file as .m4a — then opens the
        // share sheet so it can be saved or sent.
        let audio = makeGlassButton(title: "提取音频")
        audioButton = audio.button
        audioButton.addTarget(self, action: #selector(didTapAudio), for: .touchUpInside)
        styleBigButton(audioButton, tint: saveGray, foreground: saveDisabledText, title: "提取音频", prominent: false)
        stack.addArrangedSubview(audio.container)
        stack.setCustomSpacing(12, after: audio.container)

        // 11. Footer disclaimer.
        let footerLabel = UILabel()
        footerLabel.text = "仅供个人保存，请尊重原作者，不要商用转载。"
        footerLabel.font = .systemFont(ofSize: 14)
        footerLabel.textColor = .secondaryLabel
        footerLabel.textAlignment = .center
        footerLabel.numberOfLines = 0
        stack.addArrangedSubview(footerLabel)

        // Content column: full width minus 24pt margins on iPhone, capped
        // at 700pt and centered on iPad (build 10 iPad adaptation) so the
        // cards and buttons don't stretch across a tablet screen.
        // The width constraint is 999, not defaultHigh: at 750 it tied
        // with labels' compression resistance and the column overflowed
        // the iPhone screen (build 11 bug). The content guide is kept at
        // least frame-wide so the centered column centers on screen.
        let stackWidth = stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -48)
        stackWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scrollView.contentLayoutGuide.widthAnchor.constraint(greaterThanOrEqualTo: scrollView.frameLayoutGuide.widthAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -16),
            stack.centerXAnchor.constraint(equalTo: scrollView.contentLayoutGuide.centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 700),
            stackWidth,
        ])

        updatePlaceholder()
        updateResultsVisibility()
    }

    func textViewDidChange(_ textView: UITextView) {
        updatePlaceholder()
    }

    func updatePlaceholder() {
        placeholderLabel.isHidden = !(linkTextView.text ?? "").isEmpty
    }

    func updateResultsVisibility() {
        let empty = items.isEmpty
        emptyStateView.isHidden = !empty
        collectionView.isHidden = empty
        updateCollectionHeight()
    }

    // Grid columns follow the available width (build 10 iPad adaptation):
    // 3 on iPhone, more on wider screens, keeping cells around 128pt.
    func gridColumns(for width: CGFloat) -> Int {
        return max(3, Int((width + 8) / 128))
    }

    func updateCollectionHeight() {
        guard !items.isEmpty else {
            collectionHeightConstraint.constant = 0
            return
        }
        let width = min(view.bounds.width - 48, 700)
        let columns = gridColumns(for: width)
        let cell = (width - CGFloat(columns - 1) * 8) / CGFloat(columns)
        let rows = ceil(CGFloat(items.count) / CGFloat(columns))
        collectionHeightConstraint.constant = rows * cell + (rows - 1) * 8
    }

    func setupHiddenWebView() {
        let config = WKWebViewConfiguration()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        webView.customUserAgent = xhsDesktopUA
        webView.navigationDelegate = self
        webView.alpha = 0
        view.addSubview(webView)
    }

    // MARK: - Collection view

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        return items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "MediaCell", for: indexPath) as! MediaCell
        let item = items[indexPath.item]
        let cached = thumbCache.object(forKey: item.thumbURL as NSString)
        cell.configure(item: item, image: cached, selected: selectedIDs.contains(item.id))
        if cached == nil, let thumbRequest = mediaRequest(urlString: item.thumbURL, platform: item.platform, timeout: 60) {
            mediaSession.dataTask(with: thumbRequest) { [weak self] data, _, _ in
                guard let self = self, let data = data, let image = UIImage(data: data) else { return }
                self.thumbCache.setObject(image, forKey: item.thumbURL as NSString)
                DispatchQueue.main.async {
                    if let visible = self.collectionView.indexPathsForVisibleItems.first(where: { $0.item == indexPath.item }),
                       let c = self.collectionView.cellForItem(at: visible) as? MediaCell {
                        c.configure(item: item, image: image, selected: self.selectedIDs.contains(item.id))
                    }
                }
            }.resume()
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        let columns = gridColumns(for: collectionView.bounds.width)
        let width = (collectionView.bounds.width - CGFloat(columns - 1) * 8) / CGFloat(columns)
        return CGSize(width: width, height: width)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        let item = items[indexPath.item]
        if selectedIDs.contains(item.id) { selectedIDs.remove(item.id) } else { selectedIDs.insert(item.id) }
        updateSaveButton()
        collectionView.reloadItems(at: [indexPath])
    }

    func updateSaveButton() {
        let n = selectedIDs.count
        let title = "保存选中到相册 (\(n))"
        if n == 0 {
            styleBigButton(saveButton, tint: saveGray, foreground: saveDisabledText, title: title, prominent: false)
        } else {
            styleBigButton(saveButton, tint: accentRed, foreground: .white, title: title, prominent: true)
        }
        let hasAudioTarget = selectedItems.contains(where: { $0.kind == "video" || !$0.audioURLs.isEmpty })
        audioButton.isEnabled = hasAudioTarget
        qualityRow.isHidden = !items.contains(where: { $0.platform == "douyin" && $0.kind == "video" })
        styleBigButton(audioButton, tint: hasAudioTarget ? accentRed : saveGray, foreground: hasAudioTarget ? .white : saveDisabledText, title: "提取音频", prominent: hasAudioTarget)
    }

    // MARK: - Top buttons

    @objc func didTapPaste() {
        if let s = UIPasteboard.general.string, !s.isEmpty {
            linkTextView.text = s
            updatePlaceholder()
            setStatus("已粘贴，点解析下载。")
        } else {
            setStatus("剪贴板里没有文字，先去小红书或抖音复制链接。")
        }
    }

    @objc func didTapClear() {
        linkTextView.text = ""
        items = []
        selectedIDs.removeAll()
        currentNote = nil
        infoLabel.text = ""
        infoRow.isHidden = true
        updateSaveButton()
        updatePlaceholder()
        updateResultsVisibility()
        collectionView.reloadData()
        setStatus("已清空。")
    }

    @objc func didTapSelectAll() {
        if selectedIDs.count == items.count && !items.isEmpty {
            selectedIDs.removeAll()
        } else {
            selectedIDs = Set(items.map { $0.id })
        }
        updateSaveButton()
        collectionView.reloadData()
    }

    @objc func didTapOpenNote() {
        guard let note = currentNote, let url = URL(string: note.pageURL) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    // Manual platform pick (build 16): nil = 自动 (URL auto-detect).
    var selectedPlatformOverride: SharePlatform? {
        switch platformControl?.selectedSegmentIndex ?? 0 {
        case 1: return .xiaohongshu
        case 2: return .douyin
        case 3: return .kuaishou
        case 4: return .wechat
        default: return nil
        }
    }

    // Currently picked Douyin quality label ("4K" by default).
    var selectedQuality: String {
        let idx = qualityControl?.selectedSegmentIndex ?? 0
        return (idx >= 0 && idx < douyinQualityLabels.count) ? douyinQualityLabels[idx] : "4K"
    }

    // Save progress text (build 14): overall percent across the
    // batch, with the current file's download fraction folded in.
    func saveProgressText(index: Int, total: Int, fraction: Double) -> String {
        let pct = total > 0 ? Int(((Double(index) + min(max(fraction, 0), 1)) / Double(total)) * 100) : 0
        return "正在保存 \(index + 1)/\(total)（\(pct)%）"
    }

    func setStatus(_ text: String) {
        DispatchQueue.main.async { self.statusLabel.text = text }
    }

    func setSaveProgress(_ fraction: Float, visible: Bool) {
        DispatchQueue.main.async {
            self.saveProgressView.isHidden = !visible
            if visible { self.saveProgressView.setProgress(fraction, animated: true) }
        }
    }

    func showAlert(title: String, message: String) {
        DispatchQueue.main.async {
            let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "好", style: .default))
            self.present(a, animated: true)
        }
    }

    func fail(_ message: String) {
        isParsing = false
        setStatus(message)
        showAlert(title: "解析失败", message: message)
    }

    // MARK: - Parse entry

    @objc func didTapParse() {
        guard !isParsing else { return }
        let text = linkTextView.text ?? ""
        guard let firstURL = extractFirstURL(from: text) else {
            fail("链接里没有找到小红书、抖音、快手或视频号的地址，请检查复制的链接。")
            return
        }
        guard let platform = selectedPlatformOverride ?? detectPlatform(from: firstURL) else {
            fail("只支持小红书、抖音、快手和视频号的分享链接，请检查复制的链接。")
            return
        }
        isParsing = true
        currentPlatform = platform
        currentPlatformLabel = platform == .douyin ? "抖音" : (platform == .kuaishou ? "快手" : (platform == .wechat ? "视频号" : "小红书"))
        setStatus("正在解析链接…")
        if platform == .wechat {
            self.currentNote = NoteInfo(title: "", author: "", kind: "", pageURL: firstURL)
            self.parseWechatChannels(link: firstURL)
            return
        }
        if platform == .douyin {
            resolveDouyinLink(firstURL) { [weak self] finalURL in
                guard let self = self else { return }
                guard let videoID = extractDouyinID(from: finalURL) ?? extractDouyinID(from: firstURL) else {
                    self.fail("链接里没有找到抖音视频地址，请检查复制的链接。")
                    return
                }
                let pageURL = buildDouyinPageURL(videoID: videoID)
                self.currentNote = NoteInfo(title: "", author: "", kind: "", pageURL: pageURL)
                self.parseDouyinWithWebView(pageURL: pageURL)
            }
            return
        }
        if platform == .kuaishou {
            resolveKuaishouLink(firstURL) { [weak self] finalURL in
                guard let self = self else { return }
                guard let photoID = extractKuaishouPhotoID(from: finalURL) ?? extractKuaishouPhotoID(from: firstURL) else {
                    self.fail("链接里没有找到快手视频地址，请检查复制的链接。")
                    return
                }
                let pageURL = buildKuaishouPageURL(photoID: photoID)
                self.currentNote = NoteInfo(title: "", author: "", kind: "", pageURL: pageURL)
                self.parseKuaishouWithWebView(pageURL: pageURL)
            }
            return
        }
        resolveShortLink(firstURL) { [weak self] finalURL in
            guard let self = self else { return }
            guard let noteID = extractNoteID(from: finalURL) else {
                self.fail("链接里没有找到小红书地址，请检查复制的链接。")
                return
            }
            let token = queryValue("xsec_token", from: finalURL)
            let pageURL = buildPageURL(noteID: noteID, token: token)
            self.currentNote = NoteInfo(title: "", author: "", kind: "", pageURL: pageURL)
            self.parseWithWebView(pageURL: pageURL)
        }
    }


    // WeChat Channels （视频号， build 23): share links
    // (weixin.qq.com/sph/...) go through the third-party parse API
    // verified 2026-12-27 (code 200, data.url primary direct link,
    // data.video_backup[] backups, data.cover). Downloads carry the
    // channels Referer via mediaRequest(platform: "wechat"); the
    // candidate loop tries primary then backups.
    func parseWechatChannels(link: String) {
        // build 24: multi-endpoint polling. aiys was the only free
        // no-key endpoint verified working (2026-12-27 morning) but
        // returned 502 that evening; the other known endpoints need
        // a key today and fail fast, but stay in the list so a
        // future free tier works without an update. aiys retries
        // 3x with backoff; per-request timeout raised 30s -> 45s.
        let endpoints: [(base: String, attempts: Int)] = [
            ("https://api.aiys.net/api/wxsph", 3),
            ("https://api.xiaotuo.net/wxsph", 1),
            ("https://taotoken.net/api/wxsph", 1),
            ("https://api-new.ifphp.com/api/wxsph", 1),
            ("https://xiaoapis.com/api/video/weixin", 1),
        ]
        tryWechatEndpoint(link: link, endpoints: endpoints, index: 0, attempt: 1)
    }

    func tryWechatEndpoint(link: String, endpoints: [(base: String, attempts: Int)], index: Int, attempt: Int) {
        guard index < endpoints.count else {
            fail("视频号解析失败，几个接口都没返回结果（主接口可能暂时挂了），请稍后再试或换条新链接。")
            return
        }
        let ep = endpoints[index]
        var comps = URLComponents(string: ep.base)
        comps?.queryItems = [URLQueryItem(name: "url", value: link)]
        guard let apiURL = comps?.url else {
            tryWechatEndpoint(link: link, endpoints: endpoints, index: index + 1, attempt: 1)
            return
        }
        var request = URLRequest(url: apiURL)
        request.setValue(kuaishouMobileUA, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 45
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            DispatchQueue.main.async {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if error == nil, status == 200, let data = data,
                   let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   self.handleWechatResult(root: root) {
                    return
                }
                if attempt < ep.attempts {
                    let delay = Double(attempt * 2)
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.tryWechatEndpoint(link: link, endpoints: endpoints, index: index, attempt: attempt + 1)
                    }
                } else {
                    self.tryWechatEndpoint(link: link, endpoints: endpoints, index: index + 1, attempt: 1)
                }
            }
        }.resume()
    }

    // Returns true when the payload carried usable media.
    func handleWechatResult(root: [String: Any]) -> Bool {
        let d = (root["data"] as? [String: Any]) ?? root
        let title = (d["title"] as? String) ?? (d["desc"] as? String) ?? ""
        var author = ""
        if let a = d["author"] as? [String: Any] {
            author = (a["name"] as? String) ?? (a["nickname"] as? String) ?? (a["nick_name"] as? String) ?? ""
        } else if let a = d["author"] as? String { author = a }
        let cover = (d["cover"] as? String) ?? (d["cover_url"] as? String) ?? ""
        func urlOf(_ v: Any?) -> String {
            if let str = v as? String { return str }
            if let dict = v as? [String: Any] {
                return (dict["url"] as? String) ?? (dict["video_url"] as? String) ?? (dict["download_url"] as? String) ?? ""
            }
            return ""
        }
        var items: [MediaItem] = []
        var candidates: [String] = []
        for key in ["url", "video_url", "download_url", "play_url"] {
            let u = urlOf(d[key])
            if !u.isEmpty && !candidates.contains(u) { candidates.append(u) }
        }
        if let backups = d["video_backup"] as? [Any] {
            for b in backups {
                let u = urlOf(b)
                if !u.isEmpty && !candidates.contains(u) { candidates.append(u) }
            }
        }
        if let primary = candidates.first {
            items.append(MediaItem(id: "wx-video-0", kind: "video", primaryURL: primary,
                                   fallbackURL: candidates.count > 1 ? candidates[1] : nil,
                                   thumbURL: cover, duration: 0, platform: "wechat",
                                   videoURLs: candidates))
        }
        if let images = d["images"] as? [Any] {
            for (i, img) in images.enumerated() {
                let u = urlOf(img)
                if !u.isEmpty {
                    items.append(MediaItem(id: "wx-img-\(i)", kind: "image", primaryURL: u,
                                           fallbackURL: nil, thumbURL: u, duration: 0, platform: "wechat"))
                }
            }
        }
        guard !items.isEmpty else { return false }
        finishParse(items: items, title: title, author: author,
                    isVideo: items.contains { $0.kind == "video" })
        return true
    }

    // v.douyin.com short links (and iesdouyin.com share links) redirect
    // to the real video page. URLSession follows redirects; the final
    // response.url is the real URL. Non-short Douyin links pass through.
    func resolveDouyinLink(_ urlString: String, completion: @escaping (String) -> Void) {
        guard let url = URL(string: urlString) else { completion(urlString); return }
        let host = url.host ?? ""
        guard host.contains("v.douyin.com") || host.contains("iesdouyin.com") else {
            completion(urlString)
            return
        }
        var request = URLRequest(url: url)
        request.setValue(kuaishouMobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue(douyinReferer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 20
        URLSession.shared.dataTask(with: request) { _, response, _ in
            let final = response?.url?.absoluteString ?? urlString
            DispatchQueue.main.async { completion(final) }
        }.resume()
    }

    // Kuaishou share links (v.kuaishou.com / www.kuaishou.com/f/...)
    // redirect to the real photo page on chenzhongtech; URLSession
    // follows redirects and the final response.url carries the
    // photoId. Direct chenzhongtech links pass through unchanged.
    func resolveKuaishouLink(_ urlString: String, completion: @escaping (String) -> Void) {
        guard let url = URL(string: urlString) else { completion(urlString); return }
        let host = url.host ?? ""
        guard host.contains("kuaishou.com") else {
            completion(urlString)
            return
        }
        var request = URLRequest(url: url)
        request.setValue(kuaishouMobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue(kuaishouReferer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 20
        URLSession.shared.dataTask(with: request) { _, response, _ in
            let final = response?.url?.absoluteString ?? urlString
            DispatchQueue.main.async { completion(final) }
        }.resume()
    }

    // xhslink.com / xhslink.cn short links redirect to the real note URL.
    // URLSession follows redirects; the final response.url is the real URL.
    func resolveShortLink(_ urlString: String, completion: @escaping (String) -> Void) {
        guard let url = URL(string: urlString) else { completion(urlString); return }
        let host = url.host ?? ""
        guard host.contains("xhslink.com") || host.contains("xhslink.cn") else {
            completion(urlString)
            return
        }
        var request = URLRequest(url: url)
        request.setValue(xhsDesktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue(xhsReferer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 20
        URLSession.shared.dataTask(with: request) { _, response, _ in
            let final = response?.url?.absoluteString ?? urlString
            DispatchQueue.main.async { completion(final) }
        }.resume()
    }

    // MARK: - Primary parse: hidden WKWebView

    func parseWithWebView(pageURL: String) {
        webView.customUserAgent = xhsDesktopUA
        guard let url = URL(string: pageURL) else {
            fail("链接里没有找到小红书地址，请检查复制的链接.")
            return
        }
        webDone = false
        webTimeout?.invalidate()
        webTimeout = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in
            guard let self = self, !self.webDone else { return }
            self.webDone = true
            self.webView.stopLoading()
            self.setStatus("网页加载超时，改用直接读取页面…")
            self.fallbackParse(pageURL: pageURL)
        }
        var request = URLRequest(url: url)
        request.setValue(xhsReferer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 25
        webView.load(request)
    }

    // MARK: - Primary parse (Douyin): hidden WKWebView

    func parseDouyinWithWebView(pageURL: String) {
        webView.customUserAgent = kuaishouMobileUA
        guard let url = URL(string: pageURL) else {
            fail("链接里没有找到抖音视频地址，请检查复制的链接。")
            return
        }
        webDone = false
        webTimeout?.invalidate()
        webTimeout = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in
            guard let self = self, !self.webDone else { return }
            self.webDone = true
            self.webView.stopLoading()
            self.setStatus("网页加载超时，改用直接读取页面…")
            self.fallbackDouyinParse(pageURL: pageURL)
        }
        var request = URLRequest(url: url)
        request.setValue(douyinReferer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 25
        webView.load(request)
    }

    // MARK: - Primary parse (Kuaishou): hidden WKWebView

    func parseKuaishouWithWebView(pageURL: String) {
        webView.customUserAgent = kuaishouMobileUA
        guard let url = URL(string: pageURL) else {
            fail("链接里没有找到快手视频地址，请检查复制的链接。")
            return
        }
        webDone = false
        webTimeout?.invalidate()
        webTimeout = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in
            guard let self = self, !self.webDone else { return }
            self.webDone = true
            self.webView.stopLoading()
            self.setStatus("网页加载超时，改用直接读取页面…")
            self.fallbackKuaishouParse(pageURL: pageURL)
        }
        var request = URLRequest(url: url)
        request.setValue(kuaishouReferer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 25
        webView.load(request)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !webDone else { return }
        // The page's session cookies are what Douyin binds its play URLs
        // to; copy them into the shared store mediaSession uses, before
        // parsing or downloading anything.
        syncWebViewCookies(from: webView)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self, !self.webDone else { return }
            let js: String
            switch self.currentPlatform {
            case .douyin: js = Self.douyinJsExtractor
            case .kuaishou: js = Self.kuaishouJsExtractor
            case .xiaohongshu: js = Self.jsExtractor
            case .wechat: js = Self.jsExtractor // 视频号走接口解析，不走 WebView；此处仅补齐 switch
            }
            self.webView.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self = self, !self.webDone else { return }
                guard let jsonString = result as? String,
                      let data = jsonString.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data, options: []),
                      let dict = obj as? [String: Any] else {
                    self.webDone = true
                    self.webTimeout?.invalidate()
                    self.fallbackForCurrentPlatform()
                    return
                }
                if dict["error"] != nil {
                    self.webDone = true
                    self.webTimeout?.invalidate()
                    self.fallbackForCurrentPlatform()
                    return
                }
                self.webDone = true
                self.webTimeout?.invalidate()
                switch self.currentPlatform {
                case .douyin: self.handleParsedDouyinNote(dict)
                case .kuaishou: self.handleParsedKuaishouNote(dict)
                case .xiaohongshu: self.handleParsedNote(dict)
                case .wechat: self.parseWechatChannels(link: self.currentNote?.pageURL ?? "")
                }
            }
        }
    }

    func fallbackForCurrentPlatform() {
        let pageURL = currentNote?.pageURL ?? ""
        switch currentPlatform {
        case .douyin: fallbackDouyinParse(pageURL: pageURL)
        case .kuaishou: fallbackKuaishouParse(pageURL: pageURL)
        case .xiaohongshu: fallbackParse(pageURL: pageURL)
        case .wechat: parseWechatChannels(link: pageURL)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !webDone else { return }
        webDone = true
        webTimeout?.invalidate()
        fallbackForCurrentPlatform()
    }

    // JS extractor: reads window.__INITIAL_STATE__.note.noteDetailMap and
    // returns a JSON string. Written as a Swift multiline string; the JS
    // itself uses no backslash-paren sequences, so no interpolation clash.
    static let jsExtractor = """
    (function(){
      try {
        var s = window.__INITIAL_STATE__;
        if (!s) return JSON.stringify({error: 'no_state'});
        var m = s.note && s.note.noteDetailMap;
        if (!m) return JSON.stringify({error: 'no_map'});
        var keys = Object.keys(m);
        if (!keys.length) return JSON.stringify({error: 'empty_map'});
        var n = m[keys[0]].note;
        if (!n) return JSON.stringify({error: 'no_note'});
        var out = {title: n.title || '', desc: n.desc || '', type: n.type || '', user: (n.user && n.user.nickname) || '', imageList: [], video: null};
        var il = n.imageList || [];
        for (var i = 0; i < il.length; i++) {
          var im = il[i];
          out.imageList.push({fileId: im.fileId || '', urlDefault: im.urlDefault || '', url: im.url || ''});
        }
        var v = n.video || null;
        if (v) {
          var cover = '';
          if (v.cover) { cover = v.cover.urlDefault || v.cover.url || ''; }
          out.video = {originVideoKey: (v.consumer && v.consumer.originVideoKey) || '', media: v.media || null, mediaV2: v.mediaV2 || '', coverUrl: cover, duration: v.duration || 0};
        }
        return JSON.stringify(out);
      } catch (e) {
        return JSON.stringify({error: 'js:' + String(e)});
      }
    })();
    """

    // Douyin JS extractor: reads the embedded page state and returns a
    // JSON string in the normalised shape (title / author / type /
    // video{playAddrUrls, coverUrl, duration} / images[{url}]).
    // Sources, in order: <script id="RENDER_DATA"> (its content is
    // URL-encoded JSON — decodeURIComponent first), window._ROUTER_DATA,
    // window._SSR_HYDRATED_DATA. All three carry the same
    // loaderData.video_<id>/page.videoInfoRes.item_list[0] shape
    // (or videoInfoRes / app.videoInfoRes / aweme.detail).
    // Cover is taken from video.cover, falling back to
    // video.origin_cover then video.dynamic_cover; a global
    // "origincover" search would hit avatars and BGM art.
    static let douyinJsExtractor = """
    (function(){
      try {
        function findItem(o) {
          if (!o || typeof o !== 'object') return null;
          if (o.videoInfoRes && o.videoInfoRes.item_list && o.videoInfoRes.item_list.length) return o.videoInfoRes.item_list[0];
          if (o.app && o.app.videoInfoRes && o.app.videoInfoRes.item_list && o.app.videoInfoRes.item_list.length) return o.app.videoInfoRes.item_list[0];
          if (o.loaderData && typeof o.loaderData === 'object') {
            var ks = Object.keys(o.loaderData);
            for (var k = 0; k < ks.length; k++) {
              var p = o.loaderData[ks[k]];
              if (p && p.videoInfoRes && p.videoInfoRes.item_list && p.videoInfoRes.item_list.length) return p.videoInfoRes.item_list[0];
            }
          }
          if (o.aweme && o.aweme.detail) return o.aweme.detail;
          if (o.item_list && o.item_list.length) return o.item_list[0];
          return null;
        }
        function toOut(item) {
          var out = {title: item.desc || '', author: (item.author && item.author.nickname) || '', type: '', video: null, images: [], audioUrls: [], audioTitle: ''};
          var music = item.music || {};
          if (music.play_url && music.play_url.url_list) { for (var ai = 0; ai < music.play_url.url_list.length; ai++) { if (music.play_url.url_list[ai]) out.audioUrls.push(music.play_url.url_list[ai]); } }
          out.audioTitle = music.title || music.name || '';
          var ims = item.images || [];
          for (var i = 0; i < ims.length; i++) {
            var u = (ims[i].url_list && ims[i].url_list[0]) || '';
            if (u) out.images.push({url: u});
          }
          var v = item.video || null;
          if (v && v.play_addr && v.play_addr.url_list && v.play_addr.url_list.length) {
            var cover = '';
            if (v.cover && v.cover.url_list && v.cover.url_list.length) cover = v.cover.url_list[0];
            else if (v.origin_cover && v.origin_cover.url_list && v.origin_cover.url_list.length) cover = v.origin_cover.url_list[0];
            else if (v.dynamic_cover && v.dynamic_cover.url_list && v.dynamic_cover.url_list.length) cover = v.dynamic_cover.url_list[0];
            out.type = 'video';
            out.video = {playAddrUrls: v.play_addr.url_list, downloadAddrUrls: (v.download_addr && v.download_addr.url_list) || [], coverUrl: cover, duration: v.duration || 0};
          } else if (out.images.length) {
            out.type = 'image';
          }
          return out;
        }
        var el = document.getElementById('RENDER_DATA');
        if (el && el.textContent) {
          try {
            var rd = JSON.parse(decodeURIComponent(el.textContent));
            var it = findItem(rd);
            if (it) return JSON.stringify(toOut(it));
          } catch (e1) {}
        }
        var states = [window._ROUTER_DATA, window._SSR_HYDRATED_DATA];
        for (var s = 0; s < states.length; s++) {
          var st = states[s];
          if (!st) continue;
          try { if (typeof st === 'string') st = JSON.parse(st); } catch (e2) { continue; }
          var it2 = findItem(st);
          if (it2) return JSON.stringify(toOut(it2));
        }
        return JSON.stringify({error: 'no_douyin_state'});
      } catch (e) {
        return JSON.stringify({error: 'js:' + String(e)});
      }
    })();
    """


    // Kuaishou JS extractor (build 12, DKTool reimplementation):
    // window.INIT_STATE keys are Caesar-shifted by +1; unshift them
    // and find the 'simple/info' node, whose photo carries
    // mainMvUrls (video), ext_params.atlas (image set), coverUrls
    // (single image), caption/userName, and music info for audio.
    // Returns the normalised JSON shape kuaishouNormalizedToItems
    // consumes: title / author / type / videoUrl / images / audio.
    static let kuaishouJsExtractor = """
    (function(){
      try {
        if (String(location.href).indexOf('captcha') >= 0) return JSON.stringify({error: 'captcha'});
        var S = window.INIT_STATE || {};
        var keys = Object.keys(S);
        function unshift(x) { var r = ''; for (var i = 0; i < x.length; i++) { var c = x.charCodeAt(i); r += (c > 32 && c < 127) ? String.fromCharCode(c - 1) : x[i]; } return r; }
        var node = null;
        for (var i = 0; i < keys.length; i++) { if (unshift(keys[i]).indexOf('simple/info') >= 0) { node = S[keys[i]]; break; } }
        if (!node || !node.photo) return JSON.stringify({error: 'no_kuaishou_state'});
        var p = node.photo;
        var out = {title: '', author: '', type: '', videoUrl: '', width: 0, height: 0, images: [], audioUrls: [], audioTitle: ''};
        out.title = String(p.caption || '').split('\\n')[0];
        out.author = p.userName || '';
        function addAudio(u) { if (typeof u === 'string' && u.indexOf('http') === 0 && out.audioUrls.indexOf(u) < 0) out.audioUrls.push(u); }
        function walkAudio(x, d) {
          if (d > 6 || x == null) return;
          if (typeof x === 'string') { addAudio(x); return; }
          if (Array.isArray(x)) { for (var j = 0; j < x.length; j++) walkAudio(x[j], d + 1); return; }
          if (typeof x !== 'object') return;
          var fields = ['url', 'url_list', 'urlList', 'urls', 'src', 'play_url', 'playUrl', 'audio_url', 'audioUrl'];
          for (var f = 0; f < fields.length; f++) { if (x[fields[f]] !== undefined) walkAudio(x[fields[f]], d + 1); }
        }
        var single = node.single || (p.ext_params && p.ext_params.single) || {};
        if (typeof single.music === 'string' && single.music) {
          if (single.music.indexOf('http') === 0) { addAudio(single.music); }
          else {
            var cds = single.musicCdnList || [];
            for (var ci = 0; ci < cds.length; ci++) {
              var cd = typeof cds[ci] === 'string' ? cds[ci] : cds[ci].cdn;
              if (cd) addAudio('https://' + String(cd).replace(/^https?:\\/\\//, '').replace(/\\/$/, '') + '/' + single.music.replace(/^\\//, ''));
            }
          }
        }
        var ksMusic = p.music || {};
        walkAudio(ksMusic, 0);
        out.audioTitle = ksMusic.name || ksMusic.title || '';
        if (p.mainMvUrls && p.mainMvUrls.length > 0 && p.mainMvUrls[0].url) {
          out.type = 'video';
          out.videoUrl = p.mainMvUrls[0].url;
          out.width = p.width || 0;
          out.height = p.height || 0;
        } else if (p.ext_params && p.ext_params.atlas && p.ext_params.atlas.list && p.ext_params.atlas.list.length) {
          var at = p.ext_params.atlas;
          var cdn = (at.cdn && at.cdn.length) ? at.cdn[0] : 'p4.a.yximgs.com';
          out.type = 'image';
          for (var k = 0; k < at.list.length; k++) { out.images.push({url: 'https://' + cdn + at.list[k]}); }
        } else if (p.coverUrls && p.coverUrls.length > 0 && p.coverUrls[0].url) {
          out.type = 'image';
          out.images.push({url: p.coverUrls[0].url});
        }
        return JSON.stringify(out);
      } catch (e) {
        return JSON.stringify({error: 'js:' + String(e)});
      }
    })();
    """

    // MARK: - Shared note -> MediaItem conversion

    // Converts one parsed note dict (from JS or from HTML __INITIAL_STATE__)
    // into media items. Returns nil when there is no usable media.
    func noteToItems(_ dict: [String: Any]) -> (items: [MediaItem], title: String, author: String, isVideo: Bool)? {
        let title = dict["title"] as? String ?? ""
        let author = dict["user"] as? String ?? ""
        var out: [MediaItem] = []
        if let list = dict["imageList"] as? [[String: Any]] {
            for (i, im) in list.enumerated() {
                let fileId = im["fileId"] as? String ?? ""
                let urlDefault = im["urlDefault"] as? String ?? ""
                let url = im["url"] as? String ?? ""
                if fileId.isEmpty && urlDefault.isEmpty && url.isEmpty { continue }
                let resolved = resolveImageURLs(fileId: fileId, urlDefault: urlDefault, url: url)
                if resolved.primary.isEmpty { continue }
                out.append(MediaItem(id: "img-\(i)", kind: "image", primaryURL: resolved.primary, fallbackURL: urlDefault.isEmpty ? nil : urlDefault, thumbURL: resolved.thumb, duration: 0, platform: "xhs"))
            }
        }
        var isVideo = false
        if let video = dict["video"] as? [String: Any] {
            isVideo = true
            let key = video["originVideoKey"] as? String ?? ""
            let mediaDict = video["media"] as? [String: Any]
            // Some notes carry media itself as a JSON string; treat it
            // like mediaV2 so its masterUrls are still collected.
            let mediaString = video["media"] as? String
            let mediaV2String: String? = video["mediaV2"] as? String ?? mediaString
            let mediaV2Dict: [String: Any]? = video["mediaV2"] as? [String: Any]
            let resolved = resolveVideoURLs(originVideoKey: key, mediaDict: mediaDict ?? mediaV2Dict, mediaV2String: mediaV2String)
            var duration = video["duration"] as? Double ?? 0
            if duration == 0, let d = mediaDict?["duration"] as? Double { duration = d }
            let cover = video["coverUrl"] as? String ?? ""
            var thumb = cover
            if thumb.isEmpty, let first = out.first { thumb = first.thumbURL }
            if !resolved.primary.isEmpty {
                var candidates = [resolved.primary]
                if let fb = resolved.fallback, !fb.isEmpty, fb != resolved.primary { candidates.append(fb) }
                out.append(MediaItem(id: "video-0", kind: "video", primaryURL: resolved.primary, fallbackURL: resolved.fallback, thumbURL: thumb, duration: duration, platform: "xhs", videoURLs: candidates))
            }
        }
        if out.isEmpty { return nil }
        return (out, title, author, isVideo)
    }

    func handleParsedNote(_ dict: [String: Any]) {
        guard let parsed = noteToItems(dict) else {
            fail("未找到图片或视频。")
            return
        }
        finishParse(items: parsed.items, title: parsed.title, author: parsed.author, isVideo: parsed.isVideo)
    }

    func handleParsedKuaishouNote(_ dict: [String: Any]) {
        guard let parsed = kuaishouNormalizedToItems(dict) else {
            fail("未找到图片或视频。")
            return
        }
        finishParse(items: parsed.items, title: parsed.title, author: parsed.author, isVideo: parsed.isVideo)
    }

    func handleParsedDouyinNote(_ dict: [String: Any]) {
        guard let parsed = douyinNormalizedToItems(dict) else {
            fail("未找到图片或视频。")
            return
        }
        finishParse(items: parsed.items, title: parsed.title, author: parsed.author, isVideo: parsed.isVideo)
    }

    func finishParse(items newItems: [MediaItem], title: String, author: String, isVideo: Bool) {
        isParsing = false
        items = newItems
        selectedIDs = Set(newItems.map { $0.id })
        let kind = isVideo ? "视频" : "图文"
        let pageURL = currentNote?.pageURL ?? ""
        currentNote = NoteInfo(title: title, author: author, kind: kind, pageURL: pageURL)
        let videoCount = newItems.filter { $0.kind == "video" }.count
        let imageCount = newItems.count - videoCount
        var info = currentPlatformLabel + " · " + kind
        if !title.isEmpty { info += " · " + title }
        if !author.isEmpty { info += " · 作者：" + author }
        info += " · 共 \(newItems.count) 个（图片 \(imageCount) / 视频 \(videoCount)）"
        infoLabel.text = info
        infoRow.isHidden = false
        updateSaveButton()
        updateResultsVisibility()
        collectionView.reloadData()
        setStatus("解析成功，已默认全选，点“保存选中到相册”即可保存。")
    }

    // MARK: - Fallback parse: fetch page HTML

    func fallbackParse(pageURL: String) {
        guard let url = URL(string: pageURL), !pageURL.isEmpty else {
            fail("解析失败，可能是链接过期，请重新复制。")
            return
        }
        if let wv = self.webView { syncWebViewCookies(from: wv) }
        setStatus("正在直接读取笔记页面…")
        var request = URLRequest(url: url)
        request.setValue(xhsDesktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue(xhsReferer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 25
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let self = self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data = data, let html = String(data: data, encoding: .utf8), !html.isEmpty else {
                DispatchQueue.main.async { self.fail("解析失败，可能是链接过期，请重新复制。") }
                return
            }
            if status == 404 || html.contains("笔记不存在") || html.contains("该笔记已被删除") {
                DispatchQueue.main.async { self.fail("该笔记私密、已删除或需登录。") }
                return
            }
            if let note = self.noteFromHTML(html) {
                DispatchQueue.main.async { self.handleParsedNote(note) }
                return
            }
            if let scanned = self.scanHTMLForMedia(html) {
                DispatchQueue.main.async {
                    self.finishParse(items: scanned, title: "", author: "", isVideo: scanned.contains(where: { $0.kind == "video" }))
                }
                return
            }
            DispatchQueue.main.async { self.fail("解析失败，可能是链接过期，请重新复制。") }
        }.resume()
    }

    // Regex-extract window.__INITIAL_STATE__={...}</script>, clean it,
    // and traverse noteDetailMap -> note.
    func noteFromHTML(_ html: String) -> [String: Any]? {
        let pattern = "window\\.__INITIAL_STATE__\\s*=\\s*(\\{.*?\\})\\s*</script>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: html, options: [], range: NSRange(html.startIndex..., in: html)),
              let jsonRange = Range(match.range(at: 1), in: html) else { return nil }
        let cleaned = cleanInitialStateJSON(String(html[jsonRange]))
        guard let data = cleaned.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: []),
              let rootDict = root as? [String: Any],
              let noteWrap = rootDict["note"] as? [String: Any],
              let map = noteWrap["noteDetailMap"] as? [String: Any],
              let first = map.values.first as? [String: Any],
              let note = first["note"] as? [String: Any] else { return nil }
        // Normalise to the same shape the JS extractor returns.
        var out: [String: Any] = [:]
        out["title"] = note["title"] as? String ?? ""
        if let user = note["user"] as? [String: Any] { out["user"] = user["nickname"] as? String ?? "" }
        out["type"] = note["type"] as? String ?? ""
        out["imageList"] = note["imageList"] ?? []
        if let video = note["video"] as? [String: Any] {
            var v: [String: Any] = [:]
            if let consumer = video["consumer"] as? [String: Any] {
                v["originVideoKey"] = consumer["originVideoKey"] as? String ?? ""
            }
            v["media"] = video["media"] ?? NSNull()
            v["mediaV2"] = video["mediaV2"] ?? ""
            if let cover = video["cover"] as? [String: Any] {
                v["coverUrl"] = cover["urlDefault"] as? String ?? cover["url"] as? String ?? ""
            }
            v["duration"] = video["duration"] ?? 0
            out["video"] = v
        }
        return out
    }

    // Last resort: scan the raw HTML for sns-img / sns-video-bd URLs.
    func scanHTMLForMedia(_ html: String) -> [MediaItem]? {
        func scan(pattern: String) -> [String] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
            let matches = regex.matches(in: html, options: [], range: NSRange(html.startIndex..., in: html))
            var seen = Set<String>()
            var out: [String] = []
            for m in matches {
                guard let r = Range(m.range, in: html) else { continue }
                var s = String(html[r])
                if let q = s.firstIndex(of: "?") { s = String(s[..<q]) }
                if seen.insert(s).inserted { out.append(s) }
            }
            return out
        }
        let images = scan(pattern: "https://sns-img-bd\\.xhscdn\\.com/[A-Za-z0-9_/\\-\\.]+")
        let videos = scan(pattern: "https://sns-video-bd\\.xhscdn\\.com/[A-Za-z0-9_/\\-\\.]+")
        if images.isEmpty && videos.isEmpty { return nil }
        var out: [MediaItem] = []
        for (i, u) in images.enumerated() {
            out.append(MediaItem(id: "scan-img-\(i)", kind: "image", primaryURL: u, fallbackURL: nil, thumbURL: u + "?imageView2/2/w/400/format/jpg", duration: 0, platform: "xhs"))
        }
        for (i, u) in videos.enumerated() {
            out.append(MediaItem(id: "scan-video-\(i)", kind: "video", primaryURL: u, fallbackURL: nil, thumbURL: images.first ?? "", duration: 0, platform: "xhs"))
        }
        return out
    }

    // MARK: - Fallback parse (Douyin): fetch page HTML

    func fallbackDouyinParse(pageURL: String) {
        guard let url = URL(string: pageURL), !pageURL.isEmpty else {
            fail("解析失败，可能是链接过期，请重新复制。")
            return
        }
        if let wv = self.webView { syncWebViewCookies(from: wv) }
        setStatus("正在直接读取抖音页面…")
        var request = URLRequest(url: url)
        request.setValue(kuaishouMobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue(douyinReferer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 25
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let self = self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data = data, let html = String(data: data, encoding: .utf8), !html.isEmpty else {
                DispatchQueue.main.async { self.fail("解析失败，可能是链接过期，请重新复制。") }
                return
            }
            if status == 404 || html.contains("视频不见了") || html.contains("该视频已被删除") {
                DispatchQueue.main.async { self.fail("该视频私密、已删除或需登录。") }
                return
            }
            if let note = self.douyinNoteFromHTML(html) {
                DispatchQueue.main.async { self.handleParsedDouyinNote(note) }
                return
            }
            if let scanned = self.scanDouyinHTML(html) {
                DispatchQueue.main.async {
                    self.finishParse(items: scanned, title: "", author: "", isVideo: scanned.contains(where: { $0.kind == "video" }))
                }
                return
            }
            DispatchQueue.main.async { self.fail("解析失败，可能是链接过期或抖音风控验证，请重新复制。") }
        }.resume()
    }

    // Extract the Douyin page state from HTML: RENDER_DATA (URL-encoded
    // JSON) first, then _ROUTER_DATA / _SSR_HYDRATED_DATA. Returns the
    // same normalised shape the JS extractor returns.
    // NOTE: the iesdouyin.com iteminfo API
    // (web/api/v2/aweme/iteminfo/?item_ids=...) is deliberately NOT used:
    // 2026 reports say it now needs login / signature / an anonymous
    // ttwid cookie, so it is not a reliable anonymous fallback.
    func douyinNoteFromHTML(_ html: String) -> [String: Any]? {
        // RENDER_DATA: <script id="RENDER_DATA" type="application/json">%7B...%7D</script>
        if let range = html.range(of: "<script id=\"RENDER_DATA\"") {
            let rest = html[range.upperBound...]
            if let gt = rest.firstIndex(of: ">"), let end = rest.range(of: "</script>")?.lowerBound {
                let encoded = String(rest[rest.index(after: gt)..<end])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let decoded = encoded.removingPercentEncoding,
                   let data = decoded.data(using: .utf8),
                   let root = try? JSONSerialization.jsonObject(with: data, options: []),
                   let rootDict = root as? [String: Any],
                   let item = douyinItem(from: rootDict) {
                    return normalizeDouyinItem(item)
                }
            }
        }
        // _ROUTER_DATA / _SSR_HYDRATED_DATA: window.X = {...}; — extract
        // the object with a brace-matching scan (the payload contains
        // nested objects, so a non-greedy regex would cut it short).
        for name in ["_ROUTER_DATA", "_SSR_HYDRATED_DATA"] {
            if let json = extractJSObject(html: html, variable: name),
               let data = json.data(using: .utf8),
               let root = try? JSONSerialization.jsonObject(with: data, options: []),
               let rootDict = root as? [String: Any],
               let item = douyinItem(from: rootDict) {
                return normalizeDouyinItem(item)
            }
        }
        return nil
    }

    // Extract the JSON object assigned to `window.<variable> = {...};`
    // from HTML by scanning braces (handles nested objects; tracks
    // string state so braces inside strings do not end the scan).
    func extractJSObject(html: String, variable: String) -> String? {
        guard let varRange = html.range(of: "window." + variable) else { return nil }
        let afterVar = html[varRange.upperBound...]
        guard let eq = afterVar.firstIndex(of: "=") else { return nil }
        let afterEq = afterVar[afterVar.index(after: eq)...]
        guard let start = afterEq.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString: Character? = nil
        var escaped = false
        var idx = start
        while idx < afterEq.endIndex {
            let c = afterEq[idx]
            if let q = inString {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == q { inString = nil }
            } else if c == "\"" || c == "'" {
                inString = c
            } else if c == "{" {
                depth += 1
            } else if c == "}" {
                depth -= 1
                if depth == 0 {
                    return String(afterEq[start...idx])
                }
            }
            idx = afterEq.index(after: idx)
        }
        return nil
    }

    // Last resort: scan the raw HTML for Douyin CDN media URLs.
    func scanDouyinHTML(_ html: String) -> [MediaItem]? {
        func scan(pattern: String) -> [String] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
            let matches = regex.matches(in: html, options: [], range: NSRange(html.startIndex..., in: html))
            var seen = Set<String>()
            var out: [String] = []
            for m in matches {
                guard let r = Range(m.range, in: html) else { continue }
                var s = String(html[r])
                while let last = s.last, ".,;:!?)]\"'".contains(last) { s.removeLast() }
                if seen.insert(s).inserted { out.append(s) }
            }
            return out
        }
        let videos = scan(pattern: "https://v[0-9]+-web\\.douyin\\.com/[^\"'\\s<>]+") + scan(pattern: "https://aweme\\.snssdk\\.com/[^\"'\\s<>]+")
        let images = scan(pattern: "https://p[0-9]+-sign\\.douyinpic\\.com/[^\"'\\s<>]+")
        if images.isEmpty && videos.isEmpty { return nil }
        var out: [MediaItem] = []
        for (i, u) in images.enumerated() {
            out.append(MediaItem(id: "dy-scan-img-\(i)", kind: "image", primaryURL: u, fallbackURL: nil, thumbURL: u, duration: 0, platform: "douyin"))
        }
        for (i, u) in videos.enumerated() {
            let clean = u.replacingOccurrences(of: "playwm", with: "play")
            out.append(MediaItem(id: "dy-scan-video-\(i)", kind: "video", primaryURL: clean, fallbackURL: u, thumbURL: images.first ?? "", duration: 0, platform: "douyin", videoURLs: [clean, u], qualityURLs: douyinQualityURLMap(playURLs: [clean, u])))
        }
        return out
    }

    // MARK: - Fallback parse (Kuaishou): fetch page HTML

    func fallbackKuaishouParse(pageURL: String) {
        guard let url = URL(string: pageURL), !pageURL.isEmpty else {
            fail("解析失败，可能是链接过期，请重新复制。")
            return
        }
        if let wv = self.webView { syncWebViewCookies(from: wv) }
        setStatus("正在直接读取快手页面…")
        var request = URLRequest(url: url)
        request.setValue(kuaishouMobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue(kuaishouReferer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 25
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let self = self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data = data, let html = String(data: data, encoding: .utf8), !html.isEmpty else {
                DispatchQueue.main.async { self.fail("解析失败，可能是链接过期，请重新复制。") }
                return
            }
            if status == 404 {
                DispatchQueue.main.async { self.fail("该视频私密、已删除或需登录。") }
                return
            }
            if let scanned = self.scanKuaishouHTML(html) {
                DispatchQueue.main.async {
                    self.finishParse(items: scanned, title: "", author: "", isVideo: scanned.contains(where: { $0.kind == "video" }))
                }
                return
            }
            DispatchQueue.main.async { self.fail("解析失败，可能是链接过期或快手风控验证，请重新复制。") }
        }.resume()
    }

    // Last resort: scan the raw HTML for Kuaishou CDN media URLs
    // (mp4 video files and yximgs image hosts).
    func scanKuaishouHTML(_ html: String) -> [MediaItem]? {
        func scan(pattern: String) -> [String] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
            let matches = regex.matches(in: html, options: [], range: NSRange(html.startIndex..., in: html))
            var seen = Set<String>()
            var out: [String] = []
            for m in matches {
                guard let r = Range(m.range, in: html) else { continue }
                var s = String(html[r])
                while let last = s.last, ".,;:!?)]\"'".contains(last) { s.removeLast() }
                if seen.insert(s).inserted { out.append(s) }
            }
            return out
        }
        let videos = scan(pattern: "https://[^\"'\\s<>]+\\.mp4[^\"'\\s<>]*")
        let images = scan(pattern: "https://[^\"'\\s<>]*yximgs\\.com/[^\"'\\s<>]+")
        if images.isEmpty && videos.isEmpty { return nil }
        var out: [MediaItem] = []
        for (i, u) in images.enumerated() {
            out.append(MediaItem(id: "ks-scan-img-\(i)", kind: "image", primaryURL: u, fallbackURL: nil, thumbURL: u, duration: 0, platform: "kuaishou"))
        }
        for (i, u) in videos.enumerated() {
            out.append(MediaItem(id: "ks-scan-video-\(i)", kind: "video", primaryURL: u, fallbackURL: nil, thumbURL: images.first ?? "", duration: 0, platform: "kuaishou"))
        }
        return out
    }

    // MARK: - Audio extraction (build 12, DKTool feature)

    @objc func didTapAudio() {
        let targets = selectedItems.filter { $0.kind == "video" || !$0.audioURLs.isEmpty }
        guard let item = targets.first else {
            setStatus("先解析一个视频，再点提取音频。")
            return
        }
        setStatus("正在提取音频…")
        if let audioURL = item.audioURLs.first, !audioURL.isEmpty {
            downloadAudioFile(urlString: audioURL, platform: item.platform, title: item.audioTitle) { [weak self] fileURL, failure in
                guard let self = self else { return }
                if let fileURL = fileURL {
                    DispatchQueue.main.async { self.presentAudioShare(fileURL: fileURL) }
                } else if item.kind == "video" {
                    self.extractAudioFromVideo(item: item)
                } else {
                    DispatchQueue.main.async { self.setStatus(failure ?? "音频下载失败，请重新复制链接再试。") }
                }
            }
            return
        }
        extractAudioFromVideo(item: item)
    }

    // Download a direct audio URL into Documents/ProfessionalToolAudio.
    // The file keeps the URL's extension when it looks like an audio
    // file, otherwise .m4a. DKTool re-encodes to MP3 with LAME; this
    // build keeps the platform's original audio file (usually AAC/
    // MP3 already) and falls back to .m4a extraction below.
    func downloadAudioFile(urlString: String, platform: String, title: String, completion: @escaping (URL?, String?) -> Void) {
        guard let request = mediaRequest(urlString: urlString, platform: platform, timeout: 300) else {
            completion(nil, "音频下载失败（链接无效）")
            return
        }
        let host = request.url?.host ?? "未知"
        mediaSession.downloadTask(with: request) { location, response, _ in
            guard let http = response as? HTTPURLResponse else {
                completion(nil, "音频下载失败（网络错误，\(host)）")
                return
            }
            guard http.statusCode == 200, let location = location else {
                completion(nil, "音频下载失败（HTTP \(http.statusCode)，\(host)）")
                return
            }
            let ext = (URL(string: urlString)?.pathExtension ?? "").lowercased()
            let safeExt = ["mp3", "m4a", "aac", "wav", "flac", "ogg"].contains(ext) ? ext : "m4a"
            let dest = self.audioFileURL(title: title, ext: safeExt)
            do {
                try FileManager.default.moveItem(at: location, to: dest)
            } catch {
                completion(nil, "音频下载失败（无法保存文件，\(host)）")
                return
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
               let size = attrs[.size] as? NSNumber, size.intValue < 1024 {
                try? FileManager.default.removeItem(at: dest)
                completion(nil, "音频下载失败（文件太小，仅 \(byteCountText(size.intValue))）")
                return
            }
            completion(dest, nil)
        }.resume()
    }

    // No direct audio URL: download the video, then export its audio
    // track as .m4a with AVFoundation (native, no LAME needed).
    func extractAudioFromVideo(item: MediaItem) {
        downloadVideoFile(item: item, quality: item.platform == "douyin" ? selectedQuality : nil) { [weak self] fileURL, failure in
            guard let self = self else { return }
            guard let fileURL = fileURL else {
                DispatchQueue.main.async { self.setStatus(failure ?? "视频下载失败，没法提取音频。") }
                return
            }
            let asset = AVURLAsset(url: fileURL)
            guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                try? FileManager.default.removeItem(at: fileURL)
                DispatchQueue.main.async { self.setStatus("这个视频没法提取音频。") }
                return
            }
            let outURL = self.audioFileURL(title: item.audioTitle, ext: "m4a")
            exporter.outputURL = outURL
            exporter.outputFileType = .m4a
            exporter.exportAsynchronously { [weak self] in
                try? FileManager.default.removeItem(at: fileURL)
                guard let self = self else { return }
                if exporter.status == .completed {
                    DispatchQueue.main.async { self.presentAudioShare(fileURL: outURL) }
                } else {
                    let reason = exporter.error?.localizedDescription ?? "未知原因"
                    DispatchQueue.main.async { self.setStatus("音频提取失败（\(reason)）。") }
                }
            }
        }
    }

    func audioFileURL(title: String, ext: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("ProfessionalToolAudio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        var base = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = "audio" }
        base = base.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "_")
        if base.count > 40 { base = String(base.prefix(40)) }
        return dir.appendingPathComponent("\(base)-\(UUID().uuidString.prefix(8))").appendingPathExtension(ext)
    }

    func presentAudioShare(fileURL: URL) {
        setStatus("音频已提取，点分享保存或发送。")
        let share = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        if let pop = share.popoverPresentationController {
            pop.sourceView = audioButton
            pop.sourceRect = audioButton.bounds
        }
        present(share, animated: true, completion: nil)
    }

    // MARK: - Save to Photos

    var selectedItems: [MediaItem] {
        return items.filter { selectedIDs.contains($0.id) }
    }

    @objc func didTapSave() {
        let targets = selectedItems
        guard !targets.isEmpty else {
            setStatus("请先在下面点选要保存的图片或视频。")
            return
        }
        // Douyin may have refreshed its session cookies after parsing
        // (e.g. via the late login popup); re-sync them into the shared
        // store before downloading, so the download uses fresh cookies.
        if let wv = webView { syncWebViewCookies(from: wv) }
        // Full photo access (build 9): the user asked for the app to be
        // able to access Photos, not add-only. .authorized and
        // .limited both allow saving, so either grant proceeds.
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
            guard let self = self else { return }
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.setStatus("没有相册访问权限，请在设置里允许本 App 访问照片。")
                    self.showAlert(title: "需要相册权限", message: "请在“设置 → Professional Tool → 照片”里允许访问照片，再回来保存。")
                }
                return
            }
            DispatchQueue.main.async { self.saveSequential(targets, index: 0, success: 0, failed: 0) }
        }
    }

    // firstFailure carries the first failure's stage + reason (e.g.
    // "视频下载失败（HTTP 403，v26-web.douyin.com）") so the final alert
    // says exactly where the save broke instead of only counting.
    func saveSequential(_ targets: [MediaItem], index: Int, success: Int, failed: Int, firstFailure: String? = nil) {
        if index >= targets.count {
            var message = "成功 \(success) 个，失败 \(failed) 个。"
            if let reason = firstFailure { message += "\n失败原因：\(reason)" }
            setSaveProgress(0, visible: false)
            setStatus(message)
            showAlert(title: "保存完成", message: message)
            return
        }
        let item = targets[index]
        setSaveProgress(Float(Double(index) / Double(targets.count)), visible: true)
        setStatus(saveProgressText(index: index, total: targets.count, fraction: 0))
        if item.kind == "video" {
            var stageText = ""
            downloadVideoFile(item: item, quality: item.platform == "douyin" ? selectedQuality : nil, progress: { [weak self] fraction in
                guard let self = self else { return }
                if fraction < 0 {
                    self.setStatus("正在保存 \(index + 1)/\(targets.count)（\(stageText) \(String(format: "%.1f", -fraction)) MB）")
                } else {
                    self.setSaveProgress(Float((Double(index) + min(max(fraction, 0), 1)) / Double(targets.count)), visible: true)
                }
                if fraction < 0 {
                    // MB text already set above; bar cannot show a %.
                } else if stageText.isEmpty {
                    self.setStatus(self.saveProgressText(index: index, total: targets.count, fraction: fraction))
                } else {
                    let pct = Int(((Double(index) + min(max(fraction, 0), 1)) / Double(targets.count)) * 100)
                    self.setStatus("正在保存 \(index + 1)/\(targets.count)（\(stageText) \(pct)%）")
                }
            }, stage: { [weak self] text in
                stageText = text
                self?.setStatus("正在保存 \(index + 1)/\(targets.count)（\(text)）")
            }) { [weak self] fileURL, failure in
                guard let self = self else { return }
                guard let fileURL = fileURL else {
                    let reason = failure ?? "视频下载失败，链接可能已过期或被拦截，请重新复制链接再试。"
                    self.setStatus(reason)
                    self.saveSequential(targets, index: index + 1, success: success, failed: failed + 1, firstFailure: firstFailure ?? reason)
                    return
                }
                self.setStatus("正在写入相册…")
                self.saveVideoFile(fileURL) { ok, detail in
                    try? FileManager.default.removeItem(at: fileURL)
                    var nextFailure = firstFailure
                    if !ok {
                        let reason = "保存到相册失败（系统拒绝\(detail.map { "：\($0)" } ?? "")）。"
                        self.setStatus(reason)
                        if nextFailure == nil { nextFailure = reason }
                    }
                    self.saveSequential(targets, index: index + 1, success: success + (ok ? 1 : 0), failed: failed + (ok ? 0 : 1), firstFailure: nextFailure)
                }
            }
        } else {
            downloadDataWithFallback(primary: item.primaryURL, fallback: item.fallbackURL, platform: item.platform) { [weak self] data, failure in
                guard let self = self else { return }
                guard let data = data else {
                    let reason = failure ?? "图片下载失败，链接可能已过期或被拦截，请重新复制链接再试。"
                    self.setStatus(reason)
                    self.saveSequential(targets, index: index + 1, success: success, failed: failed + 1, firstFailure: firstFailure ?? reason)
                    return
                }
                self.saveImageData(data) { ok, detail in
                    var nextFailure = firstFailure
                    if !ok {
                        let reason = "保存到相册失败（系统拒绝\(detail.map { "：\($0)" } ?? "")）。"
                        self.setStatus(reason)
                        if nextFailure == nil { nextFailure = reason }
                    }
                    self.saveSequential(targets, index: index + 1, success: success + (ok ? 1 : 0), failed: failed + (ok ? 0 : 1), firstFailure: nextFailure)
                }
            }
        }
    }

    // Download data, trying the primary URL first, then the fallback.
    // The completion carries a failure reason (stage + HTTP status +
    // host only, never the full signed URL) when both attempts fail.
    func downloadDataWithFallback(primary: String, fallback: String?, platform: String = "xhs", completion: @escaping (Data?, String?) -> Void) {
        fetchData(urlString: primary, platform: platform) { data, failure in
            if let data = data, !data.isEmpty { completion(data, nil); return }
            guard let fallback = fallback, !fallback.isEmpty else { completion(nil, failure); return }
            self.fetchData(urlString: fallback, platform: platform) { data, fallbackFailure in
                if let data = data, !data.isEmpty { completion(data, nil); return }
                completion(nil, fallbackFailure ?? failure)
            }
        }
    }

    func fetchData(urlString: String, platform: String = "xhs", completion: @escaping (Data?, String?) -> Void) {
        guard let request = mediaRequest(urlString: urlString, platform: platform, timeout: 60) else {
            completion(nil, "图片下载失败（链接无效）")
            return
        }
        let host = request.url?.host ?? "未知"
        mediaSession.dataTask(with: request) { data, response, _ in
            guard let http = response as? HTTPURLResponse else {
                completion(nil, "图片下载失败（网络错误，\(host)）")
                return
            }
            guard http.statusCode == 200, let data = data, !data.isEmpty else {
                completion(nil, "图片下载失败（HTTP \(http.statusCode)，\(host)）")
                return
            }
            completion(data, nil)
        }.resume()
    }

    // WebView video download (build 6): last resort when URLSession
    // gets an error page from the CDN. The download webView shares the
    // parse webView's data store, so the page's session carries over.
    func downloadVideoViaWebView(urlString: String, platform: String, progress: ((Double) -> Void)? = nil, completion: @escaping (URL?, String?) -> Void) {
        // Same main-thread rule as the downloader itself: this is
        // reached from a URLSession completion handler (background
        // queue), and touching WKWebView / UIView off the main thread
        // crashed the app on save in build 6.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.downloadVideoViaWebView(urlString: urlString, platform: platform, progress: progress, completion: completion)
            }
            return
        }
        let downloader = WebViewVideoDownloader()
        downloader.progress = progress
        videoDownloader = downloader
        downloader.download(urlString: urlString, platform: platform, from: webView, in: view) { [weak self] fileURL, failure in
            self?.videoDownloader = nil
            completion(fileURL, failure)
        }
    }

    // WKDownload video download (build 8): final fallback, same
    // main-thread rule as the fetch path (build 7 crash fix).
    func downloadVideoViaWKDownload(urlString: String, platform: String, progress: ((Double) -> Void)? = nil, completion: @escaping (URL?, String?) -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.downloadVideoViaWKDownload(urlString: urlString, platform: platform, progress: progress, completion: completion)
            }
            return
        }
        let downloader = WebViewVideoWKDownloader()
        downloader.progress = progress
        videoWKDownloader = downloader
        downloader.download(urlString: urlString, platform: platform, from: webView, in: view) { [weak self] fileURL, failure in
            self?.videoWKDownloader = nil
            completion(fileURL, failure)
        }
    }

    // Download a video to a temp .mp4 file, in order (build 8):
    // 1. every URLSession candidate (Douyin: all play variants, then
    //    all original playwm URLs, then download_addr; XHS: primary
    //    + fallback), 2. WebView fetch with the primary URL, then the
    //    fallback URL, 3. WKDownload with the primary URL. The
    //    completion carries the last failure's reason when every
    //    attempt fails.
    func downloadVideoFile(item: MediaItem, quality: String? = nil, progress: ((Double) -> Void)? = nil, stage: ((String) -> Void)? = nil, completion: @escaping (URL?, String?) -> Void) {
        var candidates = item.videoURLs
        if candidates.isEmpty {
            candidates = [item.primaryURL]
            if let f = item.fallbackURL, !f.isEmpty, f != item.primaryURL { candidates.append(f) }
        }
        // Selected quality first (build 14): DKTool's aweme play URL
        // for the picked ratio goes to the front; the page-state
        // candidates and other ratios stay behind it as fallback.
        // Before this, every page candidate (300s timeout each) was
        // tried first and Douyin saves appeared stuck with no
        // reaction.
        if let quality = quality, let qualityURL = item.qualityURLs[quality], !qualityURL.isEmpty {
            candidates = [qualityURL] + candidates.filter { $0 != qualityURL }
        }
        downloadVideoCandidates(candidates, index: 0, platform: item.platform, lastFailure: nil, progress: progress) { [weak self] fileURL, failure in
            if let fileURL = fileURL { completion(fileURL, nil); return }
            guard let self = self else { completion(nil, failure); return }
            self.tryVideoWebViewThenWKDownload(item: item, sessionFailure: failure, stage: stage, progress: progress, completion: completion)
        }
    }

    // Try the URLSession candidates one by one, in order, until one
    // downloads a real MP4. The last failure is carried forward so
    // the final alert can say what the last attempt hit.
    private func downloadVideoCandidates(_ urls: [String], index: Int, platform: String, lastFailure: String?, progress: ((Double) -> Void)? = nil, completion: @escaping (URL?, String?) -> Void) {
        guard index < urls.count else {
            completion(nil, lastFailure ?? "视频下载失败")
            return
        }
        progress?(0)
        downloadVideoURL(urls[index], platform: platform, progress: progress) { [weak self] fileURL, failure in
            if let fileURL = fileURL { completion(fileURL, nil); return }
            guard let self = self else { completion(nil, failure); return }
            self.downloadVideoCandidates(urls, index: index + 1, platform: platform, lastFailure: failure ?? lastFailure, progress: progress, completion: completion)
        }
    }

    // URLSession exhausted every candidate: WebView fetch (primary,
    // then fallback), then WKDownload (primary) as the last resort.
    private func tryVideoWebViewThenWKDownload(item: MediaItem, sessionFailure: String?, stage: ((String) -> Void)? = nil, progress: ((Double) -> Void)? = nil, completion: @escaping (URL?, String?) -> Void) {
        stage?("浏览器内下载中")
        downloadVideoViaWebView(urlString: item.primaryURL, platform: item.platform, progress: progress) { [weak self] fileURL, webFailure in
            if let fileURL = fileURL { completion(fileURL, nil); return }
            guard let self = self else { completion(nil, webFailure ?? sessionFailure); return }
            if let fb = item.fallbackURL, !fb.isEmpty, fb != item.primaryURL {
                self.downloadVideoViaWebView(urlString: fb, platform: item.platform, progress: progress) { [weak self] fileURL, webFallbackFailure in
                    if let fileURL = fileURL { completion(fileURL, nil); return }
                    guard let self = self else { completion(nil, webFallbackFailure ?? webFailure ?? sessionFailure); return }
                    self.tryVideoWKDownload(item: item, priorFailure: webFallbackFailure ?? webFailure ?? sessionFailure, stage: stage, progress: progress, completion: completion)
                }
            } else {
                self.tryVideoWKDownload(item: item, priorFailure: webFailure ?? sessionFailure, stage: stage, progress: progress, completion: completion)
            }
        }
    }

    private func tryVideoWKDownload(item: MediaItem, priorFailure: String?, stage: ((String) -> Void)? = nil, progress: ((Double) -> Void)? = nil, completion: @escaping (URL?, String?) -> Void) {
        stage?("浏览器下载中")
        downloadVideoViaWKDownload(urlString: item.primaryURL, platform: item.platform, progress: progress) { fileURL, wkFailure in
            if let fileURL = fileURL { completion(fileURL, nil); return }
            completion(nil, wkFailure ?? priorFailure ?? "视频下载失败")
        }
    }

    func downloadVideoURL(_ urlString: String, platform: String = "xhs", progress: ((Double) -> Void)? = nil, completion: @escaping (URL?, String?) -> Void) {
        guard let request = mediaRequest(urlString: urlString, platform: platform, timeout: 120) else {
            completion(nil, "视频下载失败（链接无效）")
            return
        }
        let host = request.url?.host ?? "未知"
        var progressObservation: NSKeyValueObservation?
        let session = platform == "douyin" ? douyinSession : mediaSession
        let task = session.downloadTask(with: request) { location, response, _ in
            progressObservation?.invalidate()
            guard let http = response as? HTTPURLResponse else {
                completion(nil, "视频下载失败（网络错误，\(host)）")
                return
            }
            guard http.statusCode == 200, let location = location else {
                completion(nil, "视频下载失败（HTTP \(http.statusCode)，\(host)）")
                return
            }
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("mp4")
            do {
                try FileManager.default.moveItem(at: location, to: dest)
            } catch {
                completion(nil, "视频下载失败（无法保存文件，\(host)）")
                return
            }
            // Validate the file is really an MP4 before handing it to
            // Photos: a 403 error page would otherwise be saved as a
            // broken .mp4 and fail the Photos save. The size in the
            // message tells an error page apart from a truncated file.
            guard isValidMP4(dest) else {
                let size = fileSizeText(dest)
                let preview = contentPreviewText(dest)
                try? FileManager.default.removeItem(at: dest)
                completion(nil, "视频下载失败（文件不是视频，仅 \(size)\(preview)）")
                return
            }
            completion(dest, nil)
        }
        // Report download fraction for the save progress % (build 14).
        progressObservation = task.progress.observe(\.fractionCompleted, options: [.new]) { prog, _ in
            DispatchQueue.main.async {
                if prog.totalUnitCount > 0 {
                    progress?(prog.fractionCompleted)
                } else if prog.completedUnitCount > 0 {
                    progress?(-Double(prog.completedUnitCount) / 1048576.0)
                }
            }
        }
        task.resume()
    }

    // HEIC originals are handled by UIImage itself; no manual re-encode.
    // The completion carries the system's own error text on failure
    // (build 11 diagnostic): Photos refuses imports for several
    // different reasons (corrupt/truncated file, unsupported codec,
    // storage), and the bare "系统拒绝" hid which one it was.
    func saveImageData(_ data: Data, completion: @escaping (Bool, String?) -> Void) {
        guard let image = UIImage(data: data) else { completion(false, "图片数据无法解码"); return }
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }, completionHandler: { ok, error in
            completion(ok, ok ? nil : (error?.localizedDescription ?? "系统未给出原因"))
        })
    }

    func saveVideoFile(_ fileURL: URL, completion: @escaping (Bool, String?) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
        }, completionHandler: { ok, error in
            completion(ok, ok ? nil : (error?.localizedDescription ?? "系统未给出原因"))
        })
    }
}
