<div align="center">

<img src="Copyo/Assets.xcassets/AppIcon.appiconset/icon_256x256@2x.png" width="128" height="128" alt="Copymunk 图标">

<h1>Copymunk</h1>

<p><b>复制过的一切，一键即达。</b><br>
免费、开源的剪贴板管理工具，支持 Mac、iPhone 和 iPad。</p>

<p>
<a href="https://apps.apple.com/app/id6813955206"><img src="https://img.shields.io/badge/App_Store-Download-0D96F6?logo=apple&logoColor=white" alt="在 App Store 下载"></a>
<a href="https://github.com/VibeMage/copymunk/releases/latest"><img src="https://img.shields.io/github/v/release/VibeMage/copymunk?label=DMG" alt="最新版本"></a>
<img src="https://img.shields.io/badge/macOS-14%2B-000000" alt="macOS 14+">
<img src="https://img.shields.io/badge/iOS_%2F_iPadOS-18%2B-000000" alt="iOS 与 iPadOS 18+">
<a href="LICENSE"><img src="https://img.shields.io/github/license/VibeMage/copymunk" alt="许可证：GPL-3.0"></a>
</p>

<p>
<a href="https://apps.apple.com/app/id6813955206">App Store</a> ·
<a href="https://github.com/VibeMage/copymunk/releases/latest/download/Copymunk.dmg">下载 DMG</a> ·
<a href="https://copymunk.com">copymunk.com</a>
</p>

[English](README.md) | 简体中文

</div>

<br>

<p align="center"><img src="docs/assets/mac-panel-zh.webp" alt="Mac 上的 Copymunk 面板：搜索框、筛选和一排剪贴板卡片" width="900"></p>

按下 `⇧⌘V`，剪贴板历史以一排卡片的形式浮现在 Dock 上方。直接打字搜索，按 `↩` 复制并回到你刚才所在的应用，再按 `⌘V` 粘贴。在 iPhone 和 iPad 上，同一份历史通过你自己的 iCloud 跟过来。

## 为什么选 Copymunk

- **免费、开源。** 没有广告、没有订阅、没有内购，全部代码以 GPLv3 发布在这里。
- **默认保护隐私。** Mac 上历史只存在本机，同步默认关闭；iPhone 和 iPad 上 iCloud 同步默认开启，可在设置里关掉。无论哪种，历史都只经过你自己的 iCloud 或你选的文件夹。不含任何第三方 SDK、统计或崩溃上报。
- **不需要辅助功能权限。** 全局快捷键用的是系统热键接口，Copymunk 从不申请控制你的 Mac。
- **键盘优先。** 导航、搜索、预览、固定、删除，都不用碰鼠标。
- **iPhone 和 iPad 也能用。** App Store 上是同一个 App，免费，三种设备都能装。
- **支持 18 种语言**，包括从右到左排版的阿拉伯语。

## 截图

<table>
  <tr>
    <td><img src="docs/assets/readme/02-search-zh.webp" width="440" alt="直接打字，按内容、来源应用或文件名筛选"></td>
    <td><img src="docs/assets/readme/03-preview-zh.webp" width="440" alt="按空格预览文本、链接和图片"></td>
  </tr>
  <tr>
    <td><img src="docs/assets/readme/04-pinboard-zh.webp" width="440" alt="按 ⌘P 把内容固定到 Pinboard"></td>
    <td><img src="docs/assets/readme/05-shortcuts-zh.webp" width="440" alt="面板里的全部快捷键，全局快捷键可自定义"></td>
  </tr>
</table>

<table>
  <tr>
    <td><img src="docs/assets/readme/phone-01-history-zh.webp" width="270" alt="在 iPhone 上查看 Mac 的剪贴板历史，经 iCloud 同步"></td>
    <td><img src="docs/assets/readme/phone-04-share-zh.webp" width="270" alt="从任意应用的分享菜单存进 Copymunk"></td>
    <td><img src="docs/assets/readme/phone-05-quicksave-zh.webp" width="270" alt="用操作按钮、控制中心或轻点背面快速保存"></td>
  </tr>
</table>

## 安装

- **Mac、iPhone、iPad**：[App Store](https://apps.apple.com/app/id6813955206)，免费，三种设备装的是同一个 App。Mac 需 macOS 14+，iPhone 和 iPad 需 iOS / iPadOS 18+
- **Mac 直接下载版**：[下载 DMG](https://github.com/VibeMage/copymunk/releases/latest/download/Copymunk.dmg)（各版本见 [Releases](https://github.com/VibeMage/copymunk/releases)），打开后把 Copymunk
拖进 Applications 即可。官方发布均已使用 Developer ID 签名并通过 Apple 公证——双击即可打开，
仅首次有一次「从互联网下载的 App」标准确认弹窗。
更新时把新版 DMG 里的 App 拖进 Applications 覆盖即可，`~/Library/Application Support/Copyo/` 里的历史不受影响。

## 功能

### Mac

- **剪贴板历史**：后台自动记录复制过的内容——纯文本、富文本、链接、颜色（`#RRGGBB`）、图片、文件
- **悬浮面板**：按 `⇧⌘V` 在屏幕底部、Dock 上方浮出一块玻璃面板，横向卡片流展示历史；卡片整卡淡染来源应用的颜色
- **即输即搜**：面板打开后直接键入即可过滤历史，支持按内容、文件名、来源应用搜索
- **键盘优先**：`← →` 导航、`⇥` 切换筛选、`↩` 复制并回到之前的应用、`⇧↩` 以纯文本复制、`⌘1–9` 直接复制第 N 张、`空格` 预览、`⌘P` 固定、`⌘⌫` 删除、`Esc` 关闭
- **筛选与 Pinboard**：按 全部 / 文本 / 链接 / 图片 / 颜色 / 文件 筛选；把常用内容固定到自定义分组，不受历史上限清理影响
- **来源应用标识**：卡片带类型角标、来源应用图标与「来源 · 时间」；颜色条目用内容本身的颜色
- **拖拽**：卡片可直接拖出到任何应用
- **隐私保护**：自动跳过密码管理器等标记为 Concealed/Transient 的内容；可在设置里选择要忽略的应用
- **同步（可选，三选一）**：关闭 / 文件夹 / iCloud。文件夹方式只在 Mac 之间同步：把最近 500 条历史与 Pinboard 写成快照放进 iCloud Drive
  或任意一个各台 Mac 都能读写的目录（公司 NAS、网盘同步目录等），**不传播删除**——一台 Mac 上删掉的条目在其他 Mac
  上依然保留；iCloud 方式经你自己的 iCloud 私有数据库同步，增删改全量生效，**删除会在所有设备上同时消失**。
  两种方式的数据都只经过你自己的存储，默认关闭（公司环境可保持完全离线）
- **自定义快捷键**：默认 `⇧⌘V`，可在设置中录制自己的组合键（至少含 `⌘`、`⌥`、`⌃` 之一）
- **历史上限**：100/300/500/1000/无限制，超限自动清理最旧的未固定记录。开着 iCloud 同步时，一台设备清掉的内容，其他设备上也会跟着消失，所以每台设备的上限都要看一眼（默认 500）
- **开机自启**、隐藏菜单栏图标、暂停记录、纯文本模式等设置
- **多语言界面**：跟随系统语言，共 18 种（简体中文 / 繁體中文 / English / Français / Deutsch / Español / Italiano / Português (Brasil) / Nederlands / Polski / Русский / Türkçe / 日本語 / 한국어 / ไทย / Tiếng Việt / Bahasa Indonesia / العربية，阿拉伯语按从右到左排版），基于 String Catalog

### iPhone 与 iPad

iOS 不允许 App 在后台读取剪贴板，所以 iPhone 和 iPad 版在你选定的时机保存：

- **与 Mac 同步**：iCloud 同步默认开启，Mac 上选「iCloud」同步后，复制的内容会自己出现在手机上
- **打开时保存**：每次打开或回到 Copymunk 都会读取剪贴板并保存新内容，iOS 可能会先问你是否允许粘贴（可关闭，改用系统「粘贴」按钮手动保存）
- **分享面板**：在任意 App 里选中文本、链接或图片，分享到 Copymunk，可顺手固定到 Pinboard
- **一键保存**：点控制中心里的控件；iPhone 上还可以用锁屏控件、操作按钮（iPhone 15 Pro 及之后机型）或「轻点背面」
- **小组件与快捷指令**：主屏幕「最近的内容」小组件，快捷指令和 Siri 里的「保存剪贴板」
- **卡片操作**：轻点复制，右滑固定，左滑删除，长按更多
- **iPad**：侧栏加卡片网格，可把卡片拖到其他 App，支持硬件键盘快捷键

## 快捷键

| 操作 | 快捷键 |
| --- | --- |
| 打开 / 关闭面板 | `⇧⌘V`（全局，可在设置中自定义） |
| 在卡片间导航 | `←` `→` |
| 复制选中内容并回到之前的应用 | `↩` 或双击卡片 |
| 选中卡片 | 单击卡片 |
| 以纯文本复制 | `⇧↩` |
| 直接复制第 N 张卡片 | `⌘1`–`⌘9` |
| 在筛选间循环 | `⇥` / `⇧⇥` |
| 预览选中内容 | `空格`（搜索框为空时；输入中则键入空格）或 `⌘Y` |
| 固定到 Pinboard / 取消固定 | `⌘P` |
| 搜索 | 直接输入（`⌘F` 回到搜索框并全选） |
| 删除选中内容 | `⌘⌫` |
| 关闭预览 / 清除搜索 / 关闭面板 | `Esc` |

## 从源码构建

需要 Xcode 26 或更高版本；App 本身支持 macOS 14 及以上。没有第三方依赖需要拉取。

```bash
git clone https://github.com/VibeMage/copymunk.git && cd copymunk
xcodebuild -project Copyo.xcodeproj -scheme Copyo -configuration Release -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
open build/Build/Products/Release/Copymunk.app   # 或拷贝到 /Applications
```

这条命令跳过了签名，不需要开发者账号；没签名的版本用不了 iCloud 同步。
想在 Xcode 里运行（⌘R），先打开 `Copyo.xcodeproj`，按下文换成自己的签名。

iOS / iPadOS 版在同一个工程里（scheme `Copyo iOS`，iOS 18+，与 Mac 版共用 `CopyoCore` 与 iCloud 数据），模拟器构建：

```bash
xcodebuild -project Copyo.xcodeproj -scheme "Copyo iOS" -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

工程使用 Xcode 的自动签名，Team 填的是维护者的。要用自己的 Team 签名，请在 Xcode 的
Signing & Capabilities 里换掉 Team，并把 Bundle ID 一起换成自己的：六个 target 用的都是 `dev.vibemage.Copyo`
或以它开头的 ID，归维护者的团队所有。换好 Bundle ID 之后，Team 也可以在构建时传入：

```bash
xcodebuild -project Copyo.xcodeproj -scheme Copyo -configuration Release \
  -derivedDataPath build -allowProvisioningUpdates DEVELOPMENT_TEAM=<你的 Team ID> build
```

各个 `.entitlements` 文件里还写着维护者团队的 iCloud 容器和 App Group，用自己的 Team 签名时也要改：

- **iCloud 同步**：建一个自己的容器，填进 entitlements 和 `CopyoStore.cloudKitContainerIdentifier`，并给自己的 App ID 打开推送。
  不需要同步的话，改为删掉 entitlements 里的 iCloud 和推送两项
- **iPhone 和 iPad**：历史存在 App Group 里，没有它就打不开。换成自己的 App Group，填进 entitlements 和 `CopyoStore.appGroupIdentifier`

以上步骤是对照工程文件写的，还没有用别的 Team 完整构建验证过。

发布打包、本机安装和图标流程见 [docs/maintaining.md](docs/maintaining.md)（英文）。

## 架构

工程里的几个 target：`Copyo/` 是 Mac 应用，`CopyoIOS/` 是 iPhone / iPad 应用，`CopyoShareExtension/` 是分享扩展，
`CopyoWidgets/` 是小组件和控制中心控件，`CopyoShared/` 是 iOS 各 target 共用的代码（Mac 应用也用到其中一部分），`CopyoCore/` 是两端共用的
Swift Package（存储，以及 SwiftData 模型 ClipItem、Pinboard）。另有两个 target 不在已发布的 App 里：
`CopyoKeyboard/` 是还没发布的键盘扩展，`CopyoIOSUITests/` 是 iOS 的界面测试。下面是 Mac 应用的结构：

```
Copyo/
├── App/        应用入口、菜单栏常驻（NSStatusItem）
├── Services/   剪贴板轮询监听、写回剪贴板并把焦点还给之前的应用、全局快捷键、iCloud 同步、图标取色、缩略图缓存
├── Panel/      悬浮面板（NSPanel + SwiftUI）：卡片流、搜索、筛选，预览子窗口与「已复制」轻提示
└── Settings/   设置窗口（通用 / 同步 / 快捷键 / 历史 / 关于）
```

技术要点：

- macOS 没有剪贴板变化通知 API，`ClipboardMonitor` 以 0.3s 间隔轮询 `NSPasteboard.changeCount`（所有剪贴板工具的通用做法）
- 文本优先于图片抓取：Excel/Numbers 等复制文本时会同时放一份图像渲染，必须按文本记录
- 全局快捷键使用 Carbon `RegisterEventHotKey`，零第三方依赖；应用不使用辅助功能权限
- 存储使用 SwiftData（SQLite），图片走 `externalStorage` + SHA-256 去重 + 缩略图缓存
- 同步有两条互斥的通道：文件夹方式是快照合并（iCloud Drive 或任意共享目录皆可，
  无需付费开发者账号，但不传播删除）；iCloud 方式由 SwiftData 直接镜像到 CloudKit
  私有数据库，增删改全量同步。两者共用同一份 `Copyo.store`，同一时刻只有一种生效

## 参与贡献

欢迎提 issue 和 PR，详见 [CONTRIBUTING.md](CONTRIBUTING.md)（英文）；每个 PR 都要在说明里勾选同意 [CLA](CLA.md)。

如果 Copymunk 帮你省了时间，在 GitHub 上点个 ⭐ 能让更多人看到它。

## License

[GPL-3.0](LICENSE)
