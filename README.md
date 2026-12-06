# 影枢 CineHub

一个 Flutter 跨端流媒体播放器：用**苹果CMS v10 采集接口**当订阅源，支持聚合浏览、聚合搜索、点播播放、收藏、断点续播，形态类似 TVBox / ZYPlayer，但只做「源 + 播放器」，不内置任何影视源。

- 应用名：**影枢**（CineHub）
- 包名：`com.yingshu.player`
- 版本：`0.47.1+4701`
- 目标平台：Android / iOS / Windows / macOS（同一套代码）
- 播放内核：`media_kit`（libmpv），支持 HLS(m3u8)、mp4 等直链
- 订阅格式：`https://域名/api.php/provide/vod/`
- 外挂字幕：在线搜字幕（迅雷字幕库）+ SRT/ASS/VTT 解析 + 画面叠加 + 时间轴微调
- 外挂字幕：在线搜字幕（迅雷字幕库）+ SRT/ASS/VTT 解析 + 画面叠加 + 时间轴微调

---

## 一、先补齐平台工程（必做）

本仓库只包含 `lib/` 业务代码、图标素材与配置，缺少 Android/iOS 等平台壳。因为不想让 `flutter create .` 覆盖 `lib/main.dart`，先生成到临时目录再把平台目录拷回来。

PowerShell（Windows）：

```powershell
cd C:\Users\Administrator\Doubao\chats\2026-11-21\new-chat\yingshu
flutter create --platforms=android,ios,windows,macos --org com.example --project-name yingshu "$env:TEMP\yingshu_shell"
Copy-Item -Recurse "$env:TEMP\yingshu_shell\android","$env:TEMP\yingshu_shell\ios","$env:TEMP\yingshu_shell\windows","$env:TEMP\yingshu_shell\macos" -Destination .
flutter pub get
dart run flutter_launcher_icons
powershell -ExecutionPolicy Bypass -File .\tool\apply_branding.ps1
flutter run -d windows
```

要求：Flutter ≥ 3.22（Dart ≥ 3.4）。CI 使用最新 stable，本机开发建议 3.50.x 及以上。打包 APK / IPA 由你自己执行。

> `tool/apply_branding.ps1` 会把 `applicationId` 改成 `com.yingshu.player`、应用名改成「影枢」、补 INTERNET 权限与明文流量开关、iOS 显示名与 ATS、macOS 网络权限与 AppIcon，并重跑图标生成。脚本可重复执行。

---

## 二、平台必改的几处配置

以下内容脚本已经覆盖，这里保留说明，方便你手动核对或改包名。

### 1. Android

`android/app/src/main/AndroidManifest.xml`：

```xml
<manifest ...>
    <uses-permission android:name="android.permission.INTERNET"/>
    <application
        ...
        android:usesCleartextTraffic="true">   <!-- 很多源站是 http 直链，不加会黑屏 -->
```

`android/app/build.gradle(.kts)` 里：

```gradle
applicationId = "com.yingshu.player"
namespace = "com.yingshu.player"
```

电视盒子需要的话，在 `<activity>` 内补 leanback 启动 intent。

### 2. iOS

`ios/Runner/Info.plist`：

```xml
<key>CFBundleDisplayName</key>
<string>影枢</string>
<key>NSAppTransportSecurity</key>
<dict>
  <key>NSAllowsArbitraryLoads</key>
  <true/>
</dict>
```

`ios/Podfile` 第一行放开到 `platform :ios, '13.0'`（media_kit 要求）。

### 3. macOS

`macos/Runner/DebugProfile.entitlements` 与 `Release.entitlements`：

```xml
<key>com.apple.security.network.client</key>
<true/>
```

### 4. Windows

`media_kit_libs_video` 已自带 mpv 动态库；若播放无声，确认构建输出目录存在 `libmpv-2.dll`。

---

## 三、品牌材料

```
assets/branding/
├── app_icon.png       # 1024×1024 图标母图（深空蓝 + 播放三角 + 三节点聚合网络）
└── app_icon_512.png   # 512 预览图
tool/apply_branding.ps1 # 平台品牌信息与图标落地脚本
```

- 图标来源：AI 生成后统一缩放，无任何文字/字母，小尺寸仍清晰。
- `pubspec.yaml` 中已配置 `flutter_launcher_icons`，改图标只需替换 `assets/branding/app_icon.png` 再执行一次 `dart run flutter_launcher_icons`。
- 应用内「欢迎页」直接复用该图标（`lib/widgets/brand_mark.dart`）。

---

## 四、已实现的功能

**订阅源管理**
- 添加 / 编辑 / 删除 / 启用停用，保存前可「测试连接」，直接显示分类数与最新数据条数
- 批量导入四种方式：粘贴多行 `名称,接口地址`、粘贴 JSON / TVBox 配置、从订阅链接拉取、从本地 JSON/TXT 文件导入
- 兼容 TVBox 配置：`sites` 里的 `api` / `ext` 自动换算成苹果CMS接口，`urls` 里的子配置会逐层拉取（最多 3 层）
- 接口格式可选「自动 / JSON / XML」：自动模式先按 JSON 解析、失败再按 XML 解析，`api.php/provide/vod/at/xml/` 这类 XML 源可直接用
- TVBox 的 `type: 0`（XML 通用接口）站点不再被跳过：导入时标成 XML 源；地址只写到 `/api.php/provide/vod/` 的，请求会自动补 `/at/xml/`，再退一步加 `&at=xml` 重试，三种写法都试过才判失败
- 一键复制全部源配置为 JSON
- 删除源时连带清理该源的收藏与历史
- 批量检测可用性（右上角「检测」按钮）：并发 4 路探测，卡片上标「可用 / 不可用 / 未检测」并附延迟与失败原因；测完自动把可用源启用并排到前面、不可用源关闭并排到后面，结果落盘，重启后仍保留

**浏览与检索**
- 首页：顶部「推荐 + 分类」标签栏，点击标签或左右滑动原地切换，不跳新页面；选中标签会自动滚到视野中央，滑到后面几页也不会跑出屏幕。右上角切换源、下拉刷新
- 分类列表：分页无限加载（首页标签内嵌，也可深链进入独立分类页）
- 聚合搜索：并发请求所有启用源，结果标注来源并可按来源筛选

**播放**
- 完整解析 `vod_play_from` / `vod_play_url`，支持多线路切换、上百集选集
- 片头广告自动跳过：识别 m3u8 里用 `#EXT-X-DISCONTINUITY` 拼在正片前的广告段，按其累计时长直接 seek 到正片（设置里可关）；中途断流被误判「播完」时自动从断点续播两次，不再直接跳下一集
- 画面比例跟随真实分辨率：`video_player` 只在第一帧上报一次宽高，同一路 m3u8 里「16:9 片头广告 + 9:16 正片」这种中途换源的，正片会被按广告比例拉伸。现在播放内核把 ExoPlayer 的 `onVideoSizeChanged` 通过侧信道 `com.zy.player/video_size_events` 实时推给 Dart（`core/video_size_watcher.dart`），换源后立刻按新尺寸重排画面，「跟随视频」方向模式下屏幕方向也跟着改
- 手势：单击显隐控件、双击左/右半屏 ±10 秒、进度条拖动
- 画中画比例也跟着画面走：小窗里换片源（横屏广告 → 竖屏正片）时调 `com.yingshu.player/pip` 的 `updateAspect` 重新 setPictureInPictureParams，小窗自己从横的排成竖的（Android 12+ 带无缝重排动画），不会出现正片塞在 16:9 小窗里、左右两条黑边
- 倍速 0.5×–2×、上一集/下一集、全屏（横屏 + 沉浸式）、底部选集面板
- **外挂字幕**：播放页顶栏「字幕」按钮打开底部面板，按片名自动搜（迅雷字幕库，无需 API Key），点一条即下载解析并立即叠加，不用重播；支持 SRT / ASS / VTT，GBK、UTF-16、gzip 格式的字幕文件都能解；面板里可 ±0.5 秒微调时间轴（按住连发，暂停时也实时生效）；字号四档在「设置 → 播放 → 外挂字幕字号」，按画面短边自适应；换集自动清掉上一集的字幕
- 每 5 秒记录进度，退出/切集落盘；历史页一键续播
- 自动连播下一集（设置可关）
- 外部播放器：设置里可预先指定用哪一款（原生查询设备上能接住视频地址的应用）；详情页那颗按钮是**切换开关**（显示器图标 = 应用内播放，蓝色外跳图标 = 交给第三方），点一下切模式并记住，选集、底部主按钮、自动续播都按当前模式走——外部模式下点任意一集都直接交给第三方应用

**电视直播**
- 底部新增「直播」入口：按分组浏览频道（央视 / 卫视 / 地方…），支持搜索、分组切换、多源切换
- 直播源支持四类格式：TVBox 的 `live.txt` 分组文本（`名称,#genre#`）、直播频道 JSON（`lives` / `channels`）、m3u / m3u8 播放列表、XML 直播
- 同名频道的多线路自动合并（一个频道一张卡片，标「N 路」），播放前先探测这些地址，死链直接跳过，播放失败或 12 秒没出画面自动换下一条线路
- 导入 TVBox 订阅源时自动识别配置里的 `lives`，提示里会写「另识别 N 个直播源」，不用再手动填一遍
- 直播源管理：从链接添加（自动填入剪贴板里的地址）、粘贴配置文本、单独刷新、启停、删除；解析结果缓存到本地，冷启动直接出频道
- 直播页最上面那一行是**直播源标签栏**：全部、收藏（固定第二格）、各直播源…，最后一格是「+ 源管理」；点标签切页，内容区左右滑动也是切这一栏，也就是切换直播源，滑动时会把当前标签滚到中间
- 分组条在标签栏下面，只在「全部 / 单个源」时出现（收藏页不筛分组）
- 长按频道弹出操作菜单：收藏 / 取消收藏（收藏后卡片左上角出星标）、复制播放地址；收藏与当前直播源无关，换源也还在；收藏页里的频道可直接打开
- 直播播放页底部有「收藏」按钮（实心星表示已收藏）和「画中画」按钮：进小窗后控件自动收起，系统小窗需 Android 8+ 且允许影枢画中画
- 直播页右上角有播放方式按钮（显示器 / 外跳图标）：切换「应用内播放」与「跳第三方应用播放」，选择会记住，外跳时用设置里指定的外部播放器，没指定就弹系统选择器
- 兼容中文域名（`www.饭太硬.cc` 这类自动转 punycode）与按 UA 分发的配置站；TVBox 加密配置（前置 `//` 注释也能正确解密）
- 兼容「图片伪装配置」：服务器以 `image/x-ms-bmp` 返回一张 JPEG，真正的 TVBox 配置藏在文件尾的 `<前缀>**<base64>` 里，会自动解出来再解析
- 配置里的 `//` 注释和尾逗号会先宽容化再 `jsonDecode`，不会因为一处注释整份失败
- 只支持苹果CMS采集接口 + drpy JS 站点；`csp_*` 这类需要 Java jar 的站点仍会跳过
- **JS 站点（type:3 / drpy）降级为实验功能**：不再出现在订阅源页，改到 设置 → 实验室 的「JS 站点（实验）」入口；只收 `ext` 指向规则 `.js` 的站点，`csp_*`（要 Java jar）与采集站的 `/api.php/provide/vod/`、`.json` 地址一律跳过
- JS 站点页右上角有搜索按钮，按站点自己的 `search` 规则搜片（首页的全局搜索仍只查苹果CMS源）
- 引擎侧：`flutter_js`（安卓 QuickJS）跑在内层 isolate，`req/log/local/pdfh/pdfa/pd` 全部由宿主注入；`req` 返回 `{content,headers,code}`、`request()` 返回正文，和 TVBox 的约定一致
- drpy 的 12 个依赖（drpy2 / cheerio / crypto-js / node-rsa / pako / 模板 / gbk / json5 / jinja / uri / sortName / lf_live）全部内置在 `assets/js/`，离线加载，不再依赖 GitHub 可达性
- 设置 → 实验室里有「JS 爬虫自检」：验证引擎、内置脚本、以及 88看球 这类站点能否真抓到片单（自检只作诊断，日常用「JS 站点」页）
- 自检引擎跑在独立 isolate，`req` 走本地 `127.0.0.1` 同步代理（真正请求由 `HttpClient` 异步完成），所以 https 可用、也不会再卡住界面触发「应用无响应」
- `third_party/flutter_js` 是 flutter_js 的本地副本：原版安卓模块 Java 编译目标 11、Kotlin 目标 1.8，Gradle 9 会报「Inconsistent JVM Target Compatibility」，副本里已统一到 11（`pubspec.yaml` 用 `dependency_overrides` 指过去）
- 直播用 media_kit（libmpv）内核，手机端进直播页自动横屏 + 沉浸式 + 常亮，点画面显隐控件
- m3u8 直播走**本地清单中转**（`core/hls_relay.dart`）：播放器每次取清单时现场走完整 302 链，把相对分片改写成最终主机上的绝对地址再返回，绕开 ffmpeg「相对分片以原始 URL 为基准」的老问题；同时把 demuxer 缓存调到 20 秒 / 64MiB，扛住交付偏慢的中转源

**收藏 / 历史 / 设置**
- 收藏、历史独立页，长按或侧滑删除、可清空
- 自定义请求 UA：可手动填写，另内置 7 个预设（默认浏览器、TVBox 的 `okhttp/3.12.11`、`okhttp/4.12.0`、手机 Chrome、Android TV、iPhone Safari、LibVLC），采集请求与订阅下载共用同一 UA
- 连播开关、记忆进度开关
- 外观三档，默认「跟随系统」，顺序为 跟随系统 / 浅色 / 深色（OLED 纯黑，背景与卡片均为 `#000000`，屏幕不发光）

---

## 五、代码结构

```
lib/
├── main.dart                 # 初始化 MediaKit + SharedPreferences + AppState
├── app.dart                  # MaterialApp（影枢 CineHub，深色主题）
├── core/constants.dart       # 应用名、包名、版本、默认 UA
├── models/                   # 源、影片、剧集、字幕、收藏/历史
├── data/                     # 苹果CMS 接口客户端、订阅解析、在线字幕、本地存储
├── state/app_state.dart      # 全局状态
├── theme/app_theme.dart
├── widgets/                  # 海报卡、瀑布流网格、状态视图、品牌 Logo
└── pages/                    # 首页/分类/搜索/详情/播放器/收藏/历史/设置/源管理
test/parsers_test.dart        # 播放串与订阅解析单测
tool/apply_branding.ps1       # Windows 本机品牌落地脚本
tool/apply_branding.sh        # Linux/macOS 品牌落地入口（CI 使用）
tool/patch_branding.py        # 跨平台品牌信息写入（包名、权限、显示名）
.github/workflows/build-apk.yml  # GitHub Actions 在线构建 APK
```

---

## 六、接口约定

| 用途 | 参数 |
| --- | --- |
| 首页分类 + 最新 | `?ac=list`（读取 `class[]`、`list[]`） |
| 分类分页 | `?ac=detail&t=<type_id>&pg=<page>` |
| 关键词搜索 | `?ac=detail&wd=<关键字>&pg=<page>`，失败/空结果回退 `ac=videolist` |
| 详情（含播放地址） | `?ac=detail&ids=<vod_id>` |

剧集串规则：`线路A$$$线路B` 对应 `集1$url1#集2$url2$$$...`，解析逻辑在 `lib/models/episode.dart`，单测在 `test/parsers_test.dart`。

---

## 七、已知边界

1. **只播直链**。部分源的 `vod_play_url` 是网页地址，libmpv 播不了，播放失败页会提示，需要另做按域名的解析规则。
2. **没有直播**。要加 m3u/txt 直播源，可复用 `PlayerPage` 再挂一个页签。
3. 无下载、投屏、弹幕、DRM。
4. 源站多为 http，务必开启明文流量。
5. **外挂字幕只在应用内画面里叠加**：画中画小窗是系统原生窗口，只渲染视频像素，字幕不会跟进小窗；回到应用内即恢复。桌面端同样支持，字幕按画面实际比例居中。
5. 图标、品牌名已落地，但应用商店所需的截图、隐私政策、软件著作权材料仍需自行准备。

---

## 八、在线构建 APK（GitHub Actions）

仓库已内置 `.github/workflows/build-apk.yml`，推送到 `main` 或手动触发即会在 Ubuntu 上打包出通用 release APK，无需本机装 Flutter/Android SDK。

流程：checkout → JDK 17 → 最新 Flutter stable → `flutter create --platforms=android,ios,windows,macos` 生成平台壳 → `flutter pub get` → `bash tool/apply_branding.sh` → `flutter build apk --release --split-per-abi` → `bash tool/sign_apk.sh`（有签名密钥则用 `apksigner` 正式重签）→ 上传 Artifact → 发布 GitHub Release。

产物按 CPU 架构拆分：`yingshu-<版本>-arm64-v8a.apk` / `armeabi-v7a` / `x86_64`，装 arm64 那个即可，单包约 35～40 MB。

下载方式：

1. GitHub **Releases** 页面直接下载（长期留存）。
2. **Actions → 对应一次运行 → Artifacts → `yingshu-apk-<run_number>`**（保留 30 天）。

### 正式签名（可选）

仓库 Secrets 里配好下面四项后，CI 会用正式密钥重签：

| Secret | 含义 |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | PKCS12 密钥库的 base64 文本 |
| `KEYSTORE_PASSWORD` | 密钥库密码 |
| `KEY_PASSWORD` | 密钥密码 |

密钥可由 `python3 tool/gen_keystore.py` 生成（本机无需 JDK），产物是 `yingshu-release.p12`。**密钥库和密码不要提交进仓库**，一旦丢失就无法给已安装的 App 做覆盖升级。

注意：

1. 脚本会把 `applicationId` 改为 `com.yingshu.player`，并同步搬动 `MainActivity` 的包路径，否则运行时会找不到启动 Activity。
2. 未配置签名 Secrets 时产出的是 debug key 签名的 release 包，可直接安装；配置后由 `apksigner` 重签成正式签名。
3. 没有 Flutter SDK 时不要在本机执行 `flutter build`，交给 CI。

---

## 开源协议

本项目以 **GNU General Public License v3.0（GPL-3.0）** 授权，完整条款见仓库根目录的 [`LICENSE`](LICENSE)（标准 GPL-3.0 正文，未做任何修改）。

Copyright (C) 2025-2026 影枢 CineHub 项目作者。

简单说：你可以自由使用、修改、分发本项目（包括商用），但只要你把改过的版本发布出去（发 APK、上架应用商店、做成在线服务），就必须同样以 GPL-3.0 开源完整源码，并保留原作者版权声明与许可声明。不允许把本项目（或其衍生版本）改成闭源后再分发。

如果要引用本项目的代码，请在 README 或「关于」里注明来源：`影枢 CineHub — https://github.com/vteovi/yingshu`。
