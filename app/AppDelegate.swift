import UIKit
import WebKit
import Photos

// 小红书抖音下载 (XHS Downloader) 1.0.0 build 2 — Swift + UIKit + WebKit + Photos.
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
        window?.rootViewController = DownloaderViewController()
        window?.makeKeyAndVisible()
        return true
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
    let platform: String // "xhs" or "douyin" (drives the Referer header)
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

enum SharePlatform: String {
    case xiaohongshu = "xhs"
    case douyin = "douyin"
}

// Platform detection from the pasted URL: douyin.com / iesdouyin.com /
// v.douyin.com -> Douyin; xiaohongshu.com / xhslink.com / xhslink.cn -> Xiaohongshu.
func detectPlatform(from urlString: String) -> SharePlatform? {
    let lower = urlString.lowercased()
    if lower.contains("douyin.com") || lower.contains("iesdouyin.com") { return .douyin }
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
    return "https://www.douyin.com/video/\(videoID)"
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
// video.cover only — never from a global "origincover" search (that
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
        var duration = video["duration"] as? Double ?? 0
        if duration == 0, let d = video["duration"] as? Int { duration = Double(d) }
        if duration > 1000 { duration /= 1000 }
        out["video"] = ["playAddrUrls": playURLs, "coverUrl": douyinFirstURL(video["cover"]), "duration": duration]
        out["type"] = playURLs.isEmpty ? (images.isEmpty ? "" : "image") : "video"
    } else {
        out["type"] = images.isEmpty ? "" : "image"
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
        let resolved = resolveDouyinVideoURLs(playURLs)
        if !resolved.primary.isEmpty {
            isVideo = true
            var duration = video["duration"] as? Double ?? 0
            if duration == 0, let d = video["duration"] as? Int { duration = Double(d) }
            if duration > 1000 { duration /= 1000 }
            let cover = video["coverUrl"] as? String ?? ""
            var thumb = cover
            if thumb.isEmpty, let first = out.first { thumb = first.thumbURL }
            out.append(MediaItem(id: "dy-video-0", kind: "video", primaryURL: resolved.primary, fallbackURL: resolved.fallback, thumbURL: thumb, duration: duration, platform: "douyin"))
        }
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
        checkView.backgroundColor = UIColor(red: 1, green: 36.0 / 255.0, blue: 66.0 / 255.0, alpha: 1)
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
        contentView.layer.borderColor = UIColor(red: 1, green: 36.0 / 255.0, blue: 66.0 / 255.0, alpha: 1).cgColor
        var badge = item.kind == "video" ? "视频" : "图片"
        if item.kind == "video", item.duration > 0 {
            let s = Int(item.duration)
            badge += " \(s / 60):\(String(format: "%02d", s % 60))"
        }
        badgeView.text = " " + badge + " "
    }
}

// MARK: - Main view controller

class DownloaderViewController: UIViewController, WKNavigationDelegate, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    let xhsRed = UIColor(red: 1, green: 36.0 / 255.0, blue: 66.0 / 255.0, alpha: 1)

    var linkTextView: UITextView!
    var statusLabel: UILabel!
    var infoLabel: UILabel!
    var parseButton: UIButton!
    var saveButton: UIButton!
    var selectAllButton: UIButton!
    var openNoteButton: UIButton!
    var collectionView: UICollectionView!
    var webView: WKWebView!
    var webTimeout: Timer?
    var webDone = false

    var items: [MediaItem] = []
    var selectedIDs = Set<String>()
    var currentNote: NoteInfo?
    var currentPlatform: SharePlatform = .xiaohongshu
    var currentPlatformLabel = "小红书"
    var thumbCache = NSCache<NSString, UIImage>()
    var isParsing = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        setupUI()
        setupHiddenWebView()
    }

    func makeButton(title: String, bg: UIColor, fg: UIColor) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(title, for: .normal)
        b.titleLabel?.font = .boldSystemFont(ofSize: 16)
        b.backgroundColor = bg
        b.setTitleColor(fg, for: .normal)
        b.layer.cornerRadius = 10
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 46).isActive = true
        return b
    }

    func setupUI() {
        let titleLabel = UILabel()
        titleLabel.text = "小红书抖音下载"
        titleLabel.font = .boldSystemFont(ofSize: 22)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)

        linkTextView = UITextView()
        linkTextView.font = .systemFont(ofSize: 15)
        linkTextView.layer.borderWidth = 1
        linkTextView.layer.borderColor = UIColor.systemGray3.cgColor
        linkTextView.layer.cornerRadius = 10
        linkTextView.text = ""
        linkTextView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(linkTextView)

        let pasteButton = makeButton(title: "粘贴", bg: UIColor.systemGray5, fg: .label)
        pasteButton.addTarget(self, action: #selector(didTapPaste), for: .touchUpInside)
        let clearButton = makeButton(title: "清空", bg: UIColor.systemGray5, fg: .label)
        clearButton.addTarget(self, action: #selector(didTapClear), for: .touchUpInside)
        parseButton = makeButton(title: "解析下载", bg: xhsRed, fg: .white)
        parseButton.addTarget(self, action: #selector(didTapParse), for: .touchUpInside)

        let topRow = UIStackView(arrangedSubviews: [pasteButton, clearButton, parseButton])
        topRow.axis = .horizontal
        topRow.spacing = 10
        topRow.distribution = .fillEqually
        topRow.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(topRow)

        statusLabel = UILabel()
        statusLabel.text = "在小红书或抖音点分享 → 复制链接，粘贴到上面，再点解析下载。"
        statusLabel.font = .systemFont(ofSize: 14)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)

        infoLabel = UILabel()
        infoLabel.text = ""
        infoLabel.font = .systemFont(ofSize: 14)
        infoLabel.numberOfLines = 0
        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(infoLabel)

        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 8
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(MediaCell.self, forCellWithReuseIdentifier: "MediaCell")
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)

        selectAllButton = makeButton(title: "全选", bg: UIColor.systemGray5, fg: .label)
        selectAllButton.addTarget(self, action: #selector(didTapSelectAll), for: .touchUpInside)
        saveButton = makeButton(title: "保存选中到相册 (0)", bg: xhsRed, fg: .white)
        saveButton.addTarget(self, action: #selector(didTapSave), for: .touchUpInside)
        let bottomRow = UIStackView(arrangedSubviews: [selectAllButton, saveButton])
        bottomRow.axis = .horizontal
        bottomRow.spacing = 10
        bottomRow.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottomRow)

        openNoteButton = makeButton(title: "打开原笔记", bg: UIColor.systemGray5, fg: .label)
        openNoteButton.addTarget(self, action: #selector(didTapOpenNote), for: .touchUpInside)
        openNoteButton.isHidden = true
        view.addSubview(openNoteButton)

        let noteLabel = UILabel()
        noteLabel.text = "仅供个人保存，请尊重原作者，不要商用转载。"
        noteLabel.font = .systemFont(ofSize: 12)
        noteLabel.textColor = .secondaryLabel
        noteLabel.textAlignment = .center
        noteLabel.numberOfLines = 0
        noteLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(noteLabel)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            linkTextView.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 10),
            linkTextView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            linkTextView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            linkTextView.heightAnchor.constraint(equalToConstant: 96),
            topRow.topAnchor.constraint(equalTo: linkTextView.bottomAnchor, constant: 10),
            topRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            topRow.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            statusLabel.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 10),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            infoLabel.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 4),
            infoLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            infoLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            collectionView.topAnchor.constraint(equalTo: infoLabel.bottomAnchor, constant: 8),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            bottomRow.topAnchor.constraint(equalTo: collectionView.bottomAnchor, constant: 10),
            bottomRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            bottomRow.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            openNoteButton.topAnchor.constraint(equalTo: bottomRow.bottomAnchor, constant: 10),
            openNoteButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            openNoteButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            noteLabel.topAnchor.constraint(equalTo: openNoteButton.bottomAnchor, constant: 10),
            noteLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            noteLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            noteLabel.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
        ])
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
        if cached == nil, let url = URL(string: item.thumbURL) {
            var thumbRequest = URLRequest(url: url)
            thumbRequest.setValue(item.platform == "douyin" ? douyinReferer : xhsReferer, forHTTPHeaderField: "Referer")
            thumbRequest.setValue(xhsDesktopUA, forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: thumbRequest) { [weak self] data, _, _ in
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
        let width = (collectionView.bounds.width - 16) / 3
        return CGSize(width: width, height: width)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        let item = items[indexPath.item]
        if selectedIDs.contains(item.id) { selectedIDs.remove(item.id) } else { selectedIDs.insert(item.id) }
        updateSaveButton()
        collectionView.reloadItems(at: [indexPath])
    }

    func updateSaveButton() {
        saveButton.setTitle("保存选中到相册 (\(selectedIDs.count))", for: .normal)
    }

    // MARK: - Top buttons

    @objc func didTapPaste() {
        if let s = UIPasteboard.general.string, !s.isEmpty {
            linkTextView.text = s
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
        openNoteButton.isHidden = true
        updateSaveButton()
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

    func setStatus(_ text: String) {
        DispatchQueue.main.async { self.statusLabel.text = text }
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
            fail("链接里没有找到小红书或抖音的地址，请检查复制的链接。")
            return
        }
        guard let platform = detectPlatform(from: firstURL) else {
            fail("只支持小红书和抖音的分享链接，请检查复制的链接。")
            return
        }
        isParsing = true
        currentPlatform = platform
        currentPlatformLabel = platform == .douyin ? "抖音" : "小红书"
        setStatus("正在解析链接…")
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
        request.setValue(xhsDesktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue(douyinReferer, forHTTPHeaderField: "Referer")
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

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !webDone else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self, !self.webDone else { return }
            let js = self.currentPlatform == .douyin ? Self.douyinJsExtractor : Self.jsExtractor
            self.webView.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self = self, !self.webDone else { return }
                guard let jsonString = result as? String,
                      let data = jsonString.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data, options: []),
                      let dict = obj as? [String: Any] else {
                    self.webDone = true
                    self.webTimeout?.invalidate()
                    if self.currentPlatform == .douyin {
                        self.fallbackDouyinParse(pageURL: self.currentNote?.pageURL ?? "")
                    } else {
                        self.fallbackParse(pageURL: self.currentNote?.pageURL ?? "")
                    }
                    return
                }
                if dict["error"] != nil {
                    self.webDone = true
                    self.webTimeout?.invalidate()
                    if self.currentPlatform == .douyin {
                        self.fallbackDouyinParse(pageURL: self.currentNote?.pageURL ?? "")
                    } else {
                        self.fallbackParse(pageURL: self.currentNote?.pageURL ?? "")
                    }
                    return
                }
                self.webDone = true
                self.webTimeout?.invalidate()
                if self.currentPlatform == .douyin {
                    self.handleParsedDouyinNote(dict)
                } else {
                    self.handleParsedNote(dict)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !webDone else { return }
        webDone = true
        webTimeout?.invalidate()
        if currentPlatform == .douyin {
            fallbackDouyinParse(pageURL: currentNote?.pageURL ?? "")
        } else {
            fallbackParse(pageURL: currentNote?.pageURL ?? "")
        }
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
    // Cover is taken from video.cover only; a global "origincover"
    // search would hit avatars and BGM art.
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
          var out = {title: item.desc || '', author: (item.author && item.author.nickname) || '', type: '', video: null, images: []};
          var ims = item.images || [];
          for (var i = 0; i < ims.length; i++) {
            var u = (ims[i].url_list && ims[i].url_list[0]) || '';
            if (u) out.images.push({url: u});
          }
          var v = item.video || null;
          if (v && v.play_addr && v.play_addr.url_list && v.play_addr.url_list.length) {
            var cover = '';
            if (v.cover && v.cover.url_list && v.cover.url_list.length) cover = v.cover.url_list[0];
            out.type = 'video';
            out.video = {playAddrUrls: v.play_addr.url_list, coverUrl: cover, duration: v.duration || 0};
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
                out.append(MediaItem(id: "video-0", kind: "video", primaryURL: resolved.primary, fallbackURL: resolved.fallback, thumbURL: thumb, duration: duration, platform: "xhs"))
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
        openNoteButton.isHidden = false
        updateSaveButton()
        collectionView.reloadData()
        setStatus("解析成功，已默认全选，点“保存选中到相册”即可保存。")
    }

    // MARK: - Fallback parse: fetch page HTML

    func fallbackParse(pageURL: String) {
        guard let url = URL(string: pageURL), !pageURL.isEmpty else {
            fail("解析失败，可能是链接过期，请重新复制。")
            return
        }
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
        setStatus("正在直接读取抖音页面…")
        var request = URLRequest(url: url)
        request.setValue(xhsDesktopUA, forHTTPHeaderField: "User-Agent")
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
            out.append(MediaItem(id: "dy-scan-video-\(i)", kind: "video", primaryURL: clean, fallbackURL: u, thumbURL: images.first ?? "", duration: 0, platform: "douyin"))
        }
        return out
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
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard let self = self else { return }
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.setStatus("没有相册保存权限，请在设置里允许本 App 添加照片。")
                    self.showAlert(title: "需要相册权限", message: "请在“设置 → 小红书抖音下载 → 照片”里允许添加照片，再回来保存。")
                }
                return
            }
            DispatchQueue.main.async { self.saveSequential(targets, index: 0, success: 0, failed: 0) }
        }
    }

    func saveSequential(_ targets: [MediaItem], index: Int, success: Int, failed: Int) {
        if index >= targets.count {
            let message = "成功 \(success) 个，失败 \(failed) 个。"
            setStatus(message)
            showAlert(title: "保存完成", message: message)
            return
        }
        let item = targets[index]
        setStatus("正在保存 \(index + 1)/\(targets.count)")
        if item.kind == "video" {
            downloadVideoFile(item: item) { [weak self] fileURL in
                guard let self = self else { return }
                guard let fileURL = fileURL else {
                    self.saveSequential(targets, index: index + 1, success: success, failed: failed + 1)
                    return
                }
                self.saveVideoFile(fileURL) { ok in
                    try? FileManager.default.removeItem(at: fileURL)
                    self.saveSequential(targets, index: index + 1, success: success + (ok ? 1 : 0), failed: failed + (ok ? 0 : 1))
                }
            }
        } else {
            downloadDataWithFallback(primary: item.primaryURL, fallback: item.fallbackURL, platform: item.platform) { [weak self] data in
                guard let self = self else { return }
                guard let data = data else {
                    self.saveSequential(targets, index: index + 1, success: success, failed: failed + 1)
                    return
                }
                self.saveImageData(data) { ok in
                    self.saveSequential(targets, index: index + 1, success: success + (ok ? 1 : 0), failed: failed + (ok ? 0 : 1))
                }
            }
        }
    }

    // Download data, trying the primary URL first, then the fallback.
    func downloadDataWithFallback(primary: String, fallback: String?, platform: String = "xhs", completion: @escaping (Data?) -> Void) {
        fetchData(urlString: primary, platform: platform) { data in
            if let data = data, !data.isEmpty { completion(data); return }
            guard let fallback = fallback, !fallback.isEmpty else { completion(nil); return }
            self.fetchData(urlString: fallback, platform: platform, completion: completion)
        }
    }

    func fetchData(urlString: String, platform: String = "xhs", completion: @escaping (Data?) -> Void) {
        guard let url = URL(string: urlString) else { completion(nil); return }
        var request = URLRequest(url: url)
        request.setValue(xhsDesktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue(platform == "douyin" ? douyinReferer : xhsReferer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 60
        URLSession.shared.dataTask(with: request) { data, _, _ in
            completion(data)
        }.resume()
    }

    // Download a video to a temp .mp4 file, primary then fallback.
    func downloadVideoFile(item: MediaItem, completion: @escaping (URL?) -> Void) {
        downloadVideoURL(item.primaryURL, platform: item.platform) { [weak self] fileURL in
            if let fileURL = fileURL { completion(fileURL); return }
            guard let self = self, let fallback = item.fallbackURL, !fallback.isEmpty else {
                completion(nil)
                return
            }
            self.downloadVideoURL(fallback, platform: item.platform, completion: completion)
        }
    }

    func downloadVideoURL(_ urlString: String, platform: String = "xhs", completion: @escaping (URL?) -> Void) {
        guard let url = URL(string: urlString) else { completion(nil); return }
        var request = URLRequest(url: url)
        request.setValue(xhsDesktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue(platform == "douyin" ? douyinReferer : xhsReferer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 300
        URLSession.shared.downloadTask(with: request) { location, _, _ in
            guard let location = location else { completion(nil); return }
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("mp4")
            do {
                try FileManager.default.moveItem(at: location, to: dest)
                completion(dest)
            } catch {
                completion(nil)
            }
        }.resume()
    }

    // HEIC originals are handled by UIImage itself; no manual re-encode.
    func saveImageData(_ data: Data, completion: @escaping (Bool) -> Void) {
        guard let image = UIImage(data: data) else { completion(false); return }
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }, completionHandler: { ok, _ in completion(ok) })
    }

    func saveVideoFile(_ fileURL: URL, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
        }, completionHandler: { ok, _ in completion(ok) })
    }
}
