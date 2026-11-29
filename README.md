# Professional Tool

在小红书、抖音或快手里复制一条笔记 / 视频的分享链接，粘贴到这个 App 里，解析出原图和视频，勾选后批量保存到相册；视频还可以提取音频。

- 应用名：Professional Tool，版本 1.0.0（build 13）
- 包名：com.andytransport.xhsdownloader
- 仓库：Andy-transport/XHS-Downloader

## 用法

1. 在小红书、抖音或快手打开一条笔记 / 视频，点分享 → 复制链接。
2. 打开本 App，点「粘贴」，再点「解析下载」。
3. 下面出现图片 / 视频缩略图，点一下可以取消勾选，点「全选」可以全选 / 全不选。
4. 点「保存选中到相册」，按提示允许相册权限，等它一张一张保存完。
5. 「打开原笔记」可以在 Safari 里打开这条笔记 / 视频。

## 原理

App 用一个隐藏的内置浏览器打开笔记页，读页面里嵌的数据：

- 小红书：`window.__INITIAL_STATE__`，拿到原图地址（`sns-img-bd.xhscdn.com`）和视频原片地址。原图本身是没有水印的，水印是小红书 App 在你长按保存时才加上去的，所以下下来就是干净的原图。
- 抖音：页面里的 `RENDER_DATA`（URL 编码的 JSON），其次是 `window._ROUTER_DATA` / `window._SSR_HYDRATED_DATA`，路径是 `loaderData.video_<id>/page.videoInfoRes.item_list[0]`，视频播放地址取 `video.play_addr.url_list`，把里面的 `playwm` 换成 `play` 得到无水印流（原 `playwm` 地址留作备用）；图文取 `images[].url_list`；封面取 `video.cover`，取不到时用 `video.origin_cover` / `video.dynamic_cover`。

- 快手：移动页 `v.m.chenzhongtech.com/fw/photo/<id>`，读 `window.INIT_STATE`（键名是 +1 移位过的，先还原再找 `simple/info` 节点），视频取 `photo.mainMvUrls`，图集取 `photo.ext_params.atlas`，单图取 `photo.coverUrls`，音乐取 `photo.music` / `single.music`。

如果内置浏览器解析失败，会改成直接下载页面 HTML 再解析；再失败就直接在页面里扫 CDN 地址（小红书 `sns-img` / `sns-video-bd`，抖音 `v*-web.douyin.com` / `aweme.snssdk.com` / `p*-sign.douyinpic.com`，快手 `.mp4` / `yximgs.com`）。

提取音频：解析结果里有视频时，「提取音频」按钮可用。平台给了直接音频地址（抖音 `music.play_url`、快手音乐信息）就直接下原音频文件；没有就把视频下下来，用系统 AVFoundation 把音轨导出成 `.m4a`，然后弹分享面板保存或发送。抖音视频还会多试一套清晰度地址（`aweme.snssdk.com/aweme/v1/play/` + `video_id` + `ratio` 1080p/720p/540p/360p，排在页面地址后面）。

## 限制（先说清楚）

- 链接里的参数会过期，请用刚复制的新链接，旧链接经常解析失败。
- 私密、已删除、需要登录才能看的笔记 / 视频下不了。
- 小红书和抖音的反爬都比较严，偶尔会解析失败（抖音可能弹出风控验证页），过一会儿换条新复制的链接再试。
- 抖音去水印靠 `playwm` → `play` 换地址，如抖音改版、改签名校验，可能失效，这时下载会回落到带水印的原地址。
- 抖音的 `iesdouyin.com` iteminfo 接口没有用：2026 年的资料说它现在要登录 / 签名 / 匿名 ttwid，不适合做匿名兜底。
- 小红书视频原片有时拿不到，这时会用网页播放流代替，网页流可能带小红书号水印。
- 仅供个人保存，请尊重原作者，不要商用、不要转载到别的平台。

## 打包

GitHub Actions（macOS）跑 `bash build.sh`：用 `swiftc` 编译 Swift（不签名），打包成未签名的 IPA `XHS-Downloader-1.0.0-unsigned.ipa`，侧载安装时用自己的 Apple ID 重新签名。

## 版本

- build 1：只有小红书（图片 + 视频）。
- build 2：加入抖音（视频 + 图文），应用名改为小红书抖音下载；修了一个编译错误（`creationRequestForAssetFromVideo(fileURL:)` 改为 `atFileURL:`）。
- build 3：按设计图重做界面（浅灰页面、大标题、白色输入卡片、红色液态玻璃解析按钮、虚线空状态、灰色保存按钮），应用名改为 Universal download；两个大按钮用 Apple 原生 Liquid Glass（`UIButton.Configuration.glass()`，iOS 26+，低版本用纯色按钮兜底）。
- build 4：修抖音视频保存失败（真机上 1 个视频「成功 0 个，失败 1 个」）：下载层加了一个重定向保留头部的 URLSession（跨域名重定向时把 User-Agent 和 Referer 重新带上，不再被 CDN 以 403 拒绝）；`fetchData` / `downloadVideoURL` 现在会检查 HTTP 状态码（只接受 200），视频下完后校验确实是 MP4（大于 10 KB 且第 5–8 字节为 `ftyp`），不是就当作失败、走备用地址；抖音封面取不到 `video.cover` 时改用 `origin_cover` / `dynamic_cover`；下载或保存失败时状态栏会说明原因（链接过期 / 被拦截、文件无效 / 权限不足）。
- build 5：抖音视频换新链接再试还是「成功 0 个，失败 1 个」，说明不是链接过期、也不是跳转丢请求头。最可能的原因是抖音的播放地址绑定了浏览会话：隐藏的内置浏览器里有抖音的会话 Cookie（`ttwid` / `__ac_nonce`），而 URLSession 用的是另一套 Cookie 存取，下载时没有这些 Cookie 还是会被拒绝。这一版在笔记页加载完后把内置浏览器的 Cookie（只取 `douyin.com` / `xhscdn.com` / `xiaohongshu.com` 的）同步到下载用的共享 Cookie 存储，下载会话明确使用这份存储；另外保存失败时现在会说清卡在哪一步（下载 HTTP 状态码 + 域名、文件不是视频及大小、相册拒绝），最后的完成提示里也会附上第一个失败原因，方便定位。
- build 6：第五版的诊断终于说清了真相——「视频下载失败（文件不是视频，仅 40.2 KB），已试备用链接」：主地址和备用地址都返回 HTTP 200，但拿到的都是约 40 KB 的错误页，说明抖音的 CDN 只认浏览器里的会话，URLSession 再怎么加请求头和 Cookie 也拿不到视频。这一版加了浏览器内下载兜底：URLSession 两条地址都失败后，用第二个隐藏内置浏览器（和解析用的浏览器共用 Cookie 存储）直接打开视频地址，在页面里用 `fetch`（带凭证）把视频读成字节，再按约 2 MB 一块、base64 编码传回 App，拼好后校验确实是 MP4 才存相册；超过 500 MB 的视频直接拒绝，避免内存爆炸。另外点「保存」前会重新同步一次浏览器 Cookie，以防解析后抖音又换了会话。注意：几百 MB 的长剧集走这条路会比较慢、比较占内存；如果抖音连浏览器里的 `fetch` 也拦住（跨域或验证页），这条路也会失败，失败原因会写在完成提示里。
- build 7：修第六版一按「保存」就闪退。原因：点保存后下载视频的回调跑在后台线程，而浏览器内下载那一步是在回调里直接新建内置浏览器并加进界面——iOS 要求浏览器和界面操作只能在主线程做，后台线程一碰就闪退（这也解释了为什么是「一按保存就退」：抖音的下载地址很快就返回了错误页，接着立刻走进浏览器下载那一步）。这一版让浏览器内下载的两个入口都先检查是不是主线程，不是就切回主线程再做；下载和保存本身不变。
- build 8：第七版不闪退了，但还是「成功 0 个，失败 1 个」，失败原因写着「浏览器内下载也失败：文件不是视频，仅 40.2 KB」——浏览器里用 `fetch` 拿回来的和下载器拿回来的是同一个 40.2 KB 非视频文件，说明问题不在怎么下载，而在视频地址本身：解析时只留了播放地址列表里的第一条，列表里其他 CDN 地址和 `download_addr`（抖音自己保存用的地址）全被丢掉了。这一版把整条地址列表都留下来按顺序挨个试（先试所有地址的去水印版，再试所有原始地址，最后试 `download_addr`），走完所有候选地址还不行，再依次走浏览器内 `fetch` 和浏览器自己的下载器（WKDownload，真正换了一条下载通道）；另外下载到的非视频文件现在会在失败原因里附上文件开头的 ~80 个字符，能看清那 40.2 KB 到底是网页、JSON 还是别的东西。如果所有候选地址拿回来的都是同一个 40.2 KB，说明解析到的这批地址本身已经失效，下一步就得从笔记页面里重新取一套新的地址。第一次打包没过：iOS 26 的 WKDownloadDelegate 要求 `decideDestinationUsing` 的回调是 `@MainActor @Sendable` 类型，旧写法通不过；而且 `downloadDidFinish` / `download(_:didFailWithError:resumeData:)` 才是真正的方法名，之前写的 `webView(_:download:didFinish:)` 根本不会被调用；另外 `MediaItem` 也改成显式初始化，不再依赖自动生成的初始化器。第二次打包又没过：同时写了 `decideDestinationUsing` 的回调版和异步版，两个方法在 Objective-C 里是同一个名字、互相冲突，只能留回调版那一个，异步版是编译器自动给的另一种写法、不用自己写。修完再打。
- build 9：相册权限从「仅添加」改成「完整访问照片」。保存时系统会弹出完整的照片访问授权（允许访问所有照片 / 选择照片 / 不允许），选「所有照片」或「选择照片」都能保存。`Info.plist` 里本来就有 `NSPhotoLibraryUsageDescription`，这次只改了代码里请求权限的方式（`.addOnly` → `.readWrite`），没权限时的提示文案也跟着改了。
- build 10：两处一起改。一是两个大按钮（解析下载、保存选中到相册）改成原生 Apple UI 系统按钮：去掉原来垫在玻璃后面的彩色层，改用系统自带的玻璃按钮样式——解析下载用「填充玻璃」（红色、白色字），保存按钮没选中时用「透明玻璃」，选中后变红色填充玻璃，圆角改成系统胶囊形；编译用 SDK 27.2（打包脚本本来就会优先选 27.2 的 Xcode）。二是适配 iPad：`Info.plist` 加了设备族（iPhone + iPad，不再是 iPhone 放大模式），内容宽度上限 700 居中（iPad 上卡片和按钮不会拉满整屏），图片网格列数按宽度自动算（iPhone 3 列，iPad 更多列，格子保持约 128 大小），旋转和分屏都会自动重排。
- build 13：换新图标（用户给的白色圆角方块+灰色下载箭头图，自己抠图裁成正方形，生成全部尺寸，替换原来的红图标）。其余与 build 12 相同。
- build 12：合并版，应用名改为 Professional Tool。把 DKTool 的功能用 Swift 在下载器里重做了一遍：新增快手解析（视频/图集/单图+音乐），新增「提取音频」（直接音频地址优先，没有就从视频导出 .m4a 后分享），抖音视频多试一套 aweme 清晰度地址（1080p/720p/540p/360p）。原有小红书功能完整保留。开屏图用用户给的浅色/深色两张（白底黑字/黑底白字，底部 Professional Tool），按系统深浅色自动切换，图片完整适配任意屏幕尺寸（不裁剪、无黑边）。包名不变，装上直接覆盖旧版。另外修了第 10/11 版在 iPhone 上内容溢出屏幕右边的 bug：内容列的宽度约束优先级和文字的抗压缩优先级同为 750 时会打架，文字赢了把整列撑宽；改成 999 后 iPhone 上严格按屏幕宽减边距排，iPad 上仍按 700 上限居中。
- build 11：iPad 上改成全屏打开。第 10 版在 iPad 上打开是个竖屏小窗（iPadOS 的窗口模式），`Info.plist` 加了 `UIRequiresFullScreen`，App 在 iPad 上直接全屏、不再是小窗（代价是不支持分屏/侧滑多任务）。另外把「保存到相册失败（系统拒绝）」的诊断带上了：保存失败时提示里会附上系统给的具体报错原文，能看清是文件损坏、编码不支持还是存储问题。
