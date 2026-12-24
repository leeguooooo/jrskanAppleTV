# leeguoo sports

面向实体 Apple TV 的原生 tvOS 赛事观看应用，另有共用业务层的 iPhone / iPad / Mac 版、用 Kotlin 移植的安卓手机版（`android/`），以及跑在 Cloudflare 上的网页版（`web/`，[sports.leeguoo.com](https://sports.leeguoo.com)）。

> 原名 JRKAN（2026-10-25 改名）。只改了对外显示名；Bundle ID `com.leeguoo.jrskan.tv`、安卓包名 `com.leeguoo.jrkan`、Xcode target/scheme、`JRKAN_*` CI 变量、远程配置 KV 键 `jrkan`、账号中心租户/client id 都保持不变。

tvOS 17+ · iOS 17+ · macOS 14+（Mac Catalyst）· SwiftUI · AVFoundation · XcodeGen
Android 8.0+ · Kotlin · Jetpack Compose · Media3
Web · Preact · TypeScript · 原生 HLS · Cloudflare Workers（静态资源 + API）· QuickJS

---

| 目标 | 文档 |
| --- | --- |
| 在 Apple 设备上试用 | [TestFlight](#testflight) · [界面预览](#界面) |
| 从源码构建 Apple 客户端 | [构建与测试](#构建与测试) |
| 找其他客户端 | [安卓版](#安卓版) · [网页版](#网页版) |

## 界面

赛事列表。按「正在进行 / 即将开始 / 已结束」分组，进行中显示 LIVE 与已进行分钟数，开赛时间换算成本机时区；分类 chip 带场次，右侧是搜索、刷新、设置。

![赛事列表](assets/store/ui/list-web.png)

比赛入口。点比赛直接打开中文高清 Q；失败时依次尝试其他 Q、中文 M、其他中文与高清，主播最后。手动选线默认收起，播放过程中仍可切换线路或打开数据面板。

![比赛详情](assets/store/ui/detail-web.png)

设置。自动换线、自动刷新两个开关，关注与观看记录清除，以及内容来源、隐私、遥控器说明。

![设置](assets/store/ui/settings-web.png)

iPhone 版。同一套数据与播放逻辑，界面按触屏重排：分组列表、分类 chip、下拉刷新、搜索补全；详情页关注与线路；全屏播放带关闭与线路菜单，支持画中画与 AirPlay。播放时自动转横屏，关闭后转回。

<p>
  <img src="assets/store/ui/ios-list-web.png" width="300" alt="iPhone 赛事列表">
  <img src="assets/store/ui/ios-detail-web.png" width="300" alt="iPhone 比赛详情">
</p>

iPad 与 Mac 共用一套宽屏布局：左侧分类、中间赛程、右侧比赛详情。Mac 版走 Mac Catalyst，就是这套 iPad 界面加原生窗口与菜单栏，不是另写一遍。窗口变窄（iPhone、iPad 分屏、窄 Mac 窗口）自动切回紧凑堆栈。

Top Shelf 横幅（2320×720），应用在主屏聚焦时显示。

![Top Shelf 横幅](assets/store/ui/topshelf-web.png)

应用图标（1280×768，三层视差合成预览）。沿用 leeguoo.com 的红蓝手绘风格，`lg` 标记中融入播放符号。

![应用图标](assets/store/ui/icon-web.png)

> 截图取自 Apple TV 4K 模拟器实拍。播放页是全屏 `AVPlayerViewController`，带原生传输栏、LIVE 指示与 Info 面板；因画面内嵌第三方推广，此处不附播放截图。

---

## 能力

| 能力 | 实现 |
| --- | --- |
| 比赛列表 | 读取目标站点公开首页与动态列表脚本，并接入站点同源的实时赛事事件源；线路地址按首页 `PLAY_HOSTS` 表还原 |
| 状态与排序 | 使用网页同源赛事状态，进行中且有线路的排最前；开赛时间只用于未开赛倒计时，不推断完赛 |
| 浏览 | 全部、最近观看、关注、热门、篮球、足球分类；窄栏主客队上下排列，宽栏保持横向布局 |
| 关注 | 在详情页关注球队，列表出现「关注」分类与标记；只存本机 |
| 线路 | 真正播出后才记录成功；结合上次成功线路、起播速度和失败记录优选，近期失败的线路暂时后排，仍可手动选择 |
| 自动恢复 | 持续检查播放进度；首帧等待超过 20 秒或播放中卡住 12 秒时恢复。正常暂停不触发换线；中途断流先重连当前线路，两分钟内再次失败再换线 |
| 播放 | 支持嵌套页面、转跳、相对地址及加密播放器链路；先检查播放列表，再交给 AVPlayer 全屏播放；传输栏内可切换线路 |
| 刷新 | 赛程每 5 分钟、比分独立每 30 秒检查；分别显示更新时间。比分失败保留旧数据并提示，连续失败逐步降低请求频率，回到前台检查更新 |
| 比分 | 与状态取自同一份事件数据；足球详情显示半场比分与角球，篮球显示分差与总分；未开赛、缺值或异常值不补零 |
| 最近观看 | 只记录已成功播放的最近 10 场，保留 7 天；首页一键继续当前赛程中的最近比赛，每次重新解析线路；可在设置清除 |
| 播放水印 | 播放画面右下角半透明 `leeguoo.com`，按安全区内缩摆放，不挡系统播放控件 |
| 赛事状态 | 取站点同源的实时事件源（半场、加时、点球、延期、完赛），比赛分钟按事件里的比赛用时算，不用墙钟推断；成功取到快照时，快照里已消失的比赛与网页一样移出列表。事件源取不到或数据过期时，保留静态赛程与线路入口，既不猜 LIVE 也不猜完赛 |
| 平台 | tvOS / iOS 两个目标共用 `App/Sources/Shared`，iOS 目标同时产出 iPhone、iPad 与 Mac Catalyst 三种形态；启动画面、空态插画、隐私清单齐备，最终验收设备为实体 Apple TV、iPhone 与 Mac |

## 构建与测试

```bash
xcodegen generate

xcodebuild -project JRKANApple.xcodeproj -scheme JRKANTV \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K' test

xcodebuild -project JRKANApple.xcodeproj -scheme JRKANiOS \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test

xcodebuild -project JRKANApple.xcodeproj -scheme JRKANTV \
  -sdk appletvos -configuration Release build CODE_SIGNING_ALLOWED=NO
```

Debug 包支持启动参数直达页面，模拟器核对界面时不必模拟遥控器或点击：

```bash
xcrun simctl launch <udid> com.leeguoo.jrskan.tv -route play:live   # 最新开赛且有线路的比赛，直接播放
xcrun simctl launch <udid> com.leeguoo.jrskan.tv -route detail:0    # 当前分类第 1 场的详情
```

品牌资源与界面插画由脚本合成，**不要手改 `App/Resources/Assets.xcassets`**，下次运行会被整个覆盖：

```bash
python3 assets/brand/build_assets.py
```

原始素材由 imagegen 生成，保存在 `assets/brand/src/`。标记和状态插画使用原生透明背景，打包脚本保留其透明度，不再用黑底抠图；iOS 与 Mac Catalyst 使用独立方形图标。

## TestFlight

```bash
Scripts/testflight.sh tvos            # 归档 → 用 ASC API 密钥云端签名 → 上传
Scripts/testflight.sh ios             # iPhone / iPad 版
Scripts/testflight.sh mac             # Mac Catalyst 版（归档后校验沙盒和 Apple 登录权限）
Scripts/testflight.sh all 202609051   # 三端一起，指定构建号（缺省为 UTC 时间戳）
```

前提：`~/.appstoreconnect/private_keys/AuthKey_<ID>.p8`（Admin / App Manager 角色），App Store Connect 里已有 Bundle ID 为 `com.leeguoo.jrskan.tv` 的 App 记录（App ID 6808947990，名称 JRKAN，SKU `JRKANTV-2026`，tvOS 与 iOS 两个平台挂同一条记录）。查构建处理状态：

```bash
python3 Scripts/asc_api.py GET "/v1/builds?filter[app]=6808947990&sort=-uploadedDate&limit=3"
```

**到期自动续传**：TestFlight 构建 90 天过期。`.github/workflows/testflight-renew.yml` 每周一 02:00 UTC 跑 `Scripts/renew-if-expiring.sh`，查 ASC 两端最新构建的到期日，剩余不足 14 天才重新归档上传，其余时候直接退出；也可在 Actions 页手动触发（`force` 选 `all` / `ios` / `tvos` 立即上传）。runner 上不需要证书，签名靠仓库 Secrets 里的 CI 专用 Admin 密钥（`ASC_KEY_P8` / `ASC_KEY_ID` / `ASC_ISSUER_ID`；云端签名只有 Admin 角色能用，App Manager 不行），用完即删。

站点改字段是最容易让状态整体失真的事，`JRKANLiveContract` scheme 里的实站契约测试专门断言事件源的字段与取值，站点一改跑它就能立刻定位：

```bash
xcodebuild -project JRKANApple.xcodeproj -scheme JRKANLiveContract \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K' test
```

> 模拟器测试和成功上传都不等于真机验收。完成标准是：在指定实体 Apple TV 上装上 TestFlight 构建，用遥控器打开应用、加载比赛列表、进入赛事并确认至少一条公开线路开始播放。

### 中文高清、弹幕和技术统计

播放器支持 `pjs.js` 的动态 iframe、新的 `playerConfig` 入口，以及 `playerData.en_str` 数据型入口。自动播放和手动列表统一采用中文 Q → 中文 M → 其他中文 → 其他高清 → 其他线路 → 主播的顺序，历史成功率仅影响同类线路的先后。上游地区限制或停播仍可能导致单条线路不可用。

NBA / CBA 赛事优先显示腾讯体育公开数据；腾讯缺少整张统计表时，依次由咪咕、ESPN（仅 NBA）补齐。腾讯通过线路中的比赛 ID 匹配，咪咕和 ESPN 通过公开赛程唯一匹配；均核对双方球队和开赛时间。每张表注明实际来源，不拼接不同来源的单元格，不合成综合评分。没有匹配或字段缺失时显示暂无数据或 `—`。数据面板分为「本场概况」和「技术统计」：前者显示比分、分节得分及双边球队对比，后者支持切换球队，固定球员姓名列并横向滚动其他指标。数据约每 30 秒刷新，并注明来源和更新时间。

播放器优先显示腾讯体育免登录评论弹幕，没有未显示的新评论时尝试咪咕最新评论，也可随时关闭；评论每 10 秒读取一次，按 ID 去重并限制显示密度。评论可能比视频快。数据与评论使用独立请求，失败不触发换源、不阻塞视频；离开页面或应用进入后台后停止轮询。评论仅供阅读，没有登录或发表功能。

## 安卓版

`android/` 是安卓手机版，界面结构与 iPhone 一致：底部标签（比赛 / 篮球 / 羽毛球 / 足球 / 搜索）、比分板式的分组列表、详情页选线路、全屏播放与画中画、账号中心登录。业务逻辑是 `App/Sources/Shared` 的逐文件移植，规则、正则和中文文案保持一致：

| 安卓 | 对应的 Swift |
| --- | --- |
| `data/Models.kt` | `Models.swift` |
| `data/ListingParser.kt`、`EventSnapshot.kt`、`JrsClient.kt` | `JRSListingParser.swift`、`JRSClient.swift` |
| `data/StreamResolver.kt` | `StreamResolver.swift`（JavaScriptCore 换成 Rhino 解释模式） |
| `state/MatchListModel.kt`、`MatchPlaybackModel.kt`、`Preferences.kt` | 同名 Swift 文件 |
| `account/*` | `Shared/Account/*`（只有网页 PKCE 登录，复用 iOS 的 client 和回调地址） |

**站点一改，两边都要修。** 修完 Swift 后把同一个用例补进 `android/app/src/test` 对应的测试文件，两边测试跑同一批样例。真站契约测试：

```bash
cd android && ./gradlew :app:testDebugUnitTest            # 单元测试
./gradlew :app:testDebugUnitTest --tests '*LiveSite*' -PjrkanLive=1 --rerun   # 真站：抓赛程、比分，并实际解析一条直播源
./gradlew :app:assembleDebug                               # 本地界面调试；正式包由下方工作流生成版本号并签名
```

编译需要 JDK 17+ 和 compileSdk 37（`sdkmanager "platforms;android-37.0"`）。正式 Release 打包必须提供已有发布密钥、`JRKAN_VERSION_NAME` 和递增的 `JRKAN_VERSION_CODE`，缺失时会失败，不会回退到 debug 签名。

安卓手机版现已同步本轮苹果端的 Q/M 优先级、点比赛自动播放、默认收起手动选线、腾讯公开评论弹幕和比赛数据面板。「本场概况」包含分节得分及球队对比；「技术统计」支持切换球队，固定姓名列并横向滚动其余指标。横屏使用紧凑比分条。评论/统计只在界面恢复到前台时轮询，故障不触发换源。

跨端样例在 `contracts/tencent-sports.json`，Apple 与 Android 测试共同读取。完整差异与验收边界见 [平台对齐记录](docs/platform-parity.md)。

**签名与发布**：正式签名密钥在 `~/.android-keys/jrkan-release.jks`（本机与 190 编译机各一份，密码在同目录的 `jrkan-release.properties`），CI 用的是仓库 Secrets 里的同一把（`ANDROID_KEYSTORE_BASE64` / `ANDROID_KEYSTORE_PASSWORD` / `ANDROID_KEY_ALIAS` / `ANDROID_KEY_PASSWORD`）。**这把密钥丢了，已装的用户就无法覆盖升级**，只能卸载重装。

`.github/workflows/android.yml` 对 `android/` 的每次改动跑测试；推 `android-v*` 标签（或在 Actions 页手动运行）会打正式签名的 APK，挂到**草稿** Release 上：

```bash
git tag android-v1.0.1 && git push origin android-v1.0.1
```

与 Apple 端同一条产品决定：只给内部成员装，草稿 Release 不公开发布，不上架任何应用商店。

## 网页版

[sports.leeguoo.com](https://sports.leeguoo.com)，登录 leeguoo 账号后可看，功能与 App 同步：赛程分组、分类与搜索、比分与事件状态、关注与最近观看、中文高清优先自动起播、失效自动换线与断流重连、腾讯/咪咕/ESPN 比赛数据、弹幕、远程配置的水印与横幅。窄屏是 iPhone 式堆栈，宽屏是 iPad/Mac 式列表 + 详情。没有录像与 AirPlay。

一个 Worker（`leeguoo-sports-web`）同时托管静态页面和 `/api`、`/auth`：

- 赛程、事件源、线路页和站点播放器脚本都在 Worker 里解析；播放器脚本在 QuickJS（wasm）沙箱里执行，浏览器只拿到校验过的 m3u8，视频直接从线路 CDN 播放，不经过 Cloudflare。
- **第三方看不到我们**：Worker 的子请求会被 Cloudflare 强制加 `Cf-Worker: leeguoo.com`，所以所有对外抓取（jrs03、线路页、播放器脚本、腾讯/咪咕/ESPN）都加密交给 `web/relay/` 的出口中转，从腾讯云上海的 VM 发出，只带 UA 和上游自己的 Referer；中转没配好时 Worker 直接拒绝抓取，不会退回直连。视频在 `sandbox` 的 iframe（`public/player.html`）里只用浏览器自带的 HLS 播放（不用 hls.js，它的请求一定带 Origin），线路 CDN 收到的 m3u8/ts 请求没有 Origin、没有 Referer、没有 Cookie（2026-10-25 用记录请求头的测试端点在 Chrome 155 上实测）。没有原生 HLS 的浏览器（如 Firefox）会提示换用 Chrome、Edge 或 Safari。
- 登录走账号中心（client `leeguoo-sports-web`，授权码 + PKCE，Worker 在服务端换 token），会话是加密的 HttpOnly cookie，不用 KV/D1。所有 `/api` 都要登录；线路地址由 Worker 签名后才能回传，比赛数据接口是固定白名单，不是通用代理。
- 赛程（60 秒）、事件源（10 秒）、线路页（60 秒）、解析结果（30 秒）放在边缘缓存里共享，上游压力不随观看人数增长。

```bash
cd web
npm install
npm test                 # 与 Swift / Kotlin 共用 contracts/ 下的契约样例
npm run build            # tsc（页面 + Worker）+ vite
npm run deploy           # 部署到 sports.leeguoo.com（Cloudflare 账号 leeguooooo）
```

部署用的 Cloudflare 凭据：账号 leeguooooo（3d050f54…）的 API token 存在钥匙串里（`security find-generic-password -s wrangler-accounts -a leeguooooo@84ea4f04b206 -w`），作为 `CLOUDFLARE_API_TOKEN`、`CLOUDFLARE_ACCOUNT_ID=3d050f54dac3fb90c344e3889ec45792` 传给 wrangler；本机 wrangler-accounts 1.6.6 读不了钥匙串里的 token 档案。

出口中转（`web/relay/`）：`relay.mjs` 只听 127.0.0.1:18080，由 systemd `leeguoo-sports-relay` 运行（Node 22 在 `/opt/node`，密钥在 `/etc/leeguoo-sports-relay.env`），前面是 Cloudflare Tunnel `leeguoo-sports-egress`（systemd `cloudflared-egress`，HTTP/2，主机名 `sports-egress.misonote.com`），VM 不开入站端口。中转只接受用 `RELAY_SECRET` 加密、60 秒内且没用过的请求，拒绝内网、回环和云元数据地址，每跳重定向都重新检查。换密钥要同时改 VM 上的 env 文件和 `wrangler secret put RELAY_SECRET`。

本地联调：`npx wrangler dev --local`（`.dev.vars` 里放 `SESSION_SECRET`、`PUBLIC_ORIGIN=http://localhost:8787` 和 `EGRESS=direct`，本地直连上游）+ `npm run dev`。账号中心只登记了线上回调地址，本地测 API 时自己用 `worker/auth.ts` 的 `seal` 造一个会话 cookie。生产密钥有 `SESSION_SECRET`（换掉它所有人需要重新登录）和 `RELAY_SECRET`。

## 目录

| 路径 | 内容 |
| --- | --- |
| `App/Sources/Shared/` | 两端共用：模型、网络、解析、`MatchListModel`、`MatchPlaybackModel`（线路与播放状态）、`Preferences`、`DesignSystem` |
| `App/Sources/TV/` | tvOS 界面与 `AVPlayerViewController` 模态播放 |
| `App/Sources/iOS/` | iPhone / iPad / Mac 界面：`RootScreen` 按尺寸类在紧凑与分栏之间分流，`Touch*` 是三种形态共用的组件 |
| `App/Resources/` | tvOS 与 iOS 两套资源目录、启动画面 storyboard、隐私清单 |
| `assets/brand/` | 图标与插画原始素材、生成脚本、合成脚本 |
| `assets/store/` | 商店截图（3840×2160）与 README 用的缩略版 |
| `Scripts/` | TestFlight 上传脚本、导出配置、ASC API 最小客户端 |
| `android/` | 安卓版（Gradle 工程，见「安卓版」） |
| `web/` | 网页版：`src/core`（赛程、解析、线路与播放状态）、`src/sports`（比赛数据与评论）、`src/ui`（Preact 界面）、`worker/`（Cloudflare Worker） |
| `.github/workflows/android.yml` | 安卓测试与草稿 Release |
| `docs/app-store-submission.html` | 上架准备：ASC 全部字段、隐私标签、审核信息模板与阻断项 |

## 边界

应用只读取公开页面，不托管或重分发视频，不绕过登录、DRM、付费墙或地域限制。线路由第三方维护，可能随时失效。

当前为兼容第三方 HTTP 页面启用了宽松网络策略（`NSAllowsArbitraryLoads`）。正式发布前应由自有 HTTPS 后端完成解析，并收紧 App Transport Security。

> **产品决定（2026-09-05）：只做 TestFlight 内部测试，永不提交 App Store。** 原因是当前播放链路输出的第三方流内嵌境外博彩推广，且转播的是持权赛事信号，这是开发者账号封停级别的组合。取证与曾经评估过的合规路线保留在 [`docs/app-store-submission.html`](docs/app-store-submission.html)，仅作记录。
>
> 内部测试的运行规则：只加团队成员进「内部测试」组，不建外部测试组、不开公开链接（外部分发会触发 Beta 审核，标准与提审相同）；TestFlight 构建 90 天过期，到期前跑一次 `Scripts/testflight.sh` 重新上传即可。
