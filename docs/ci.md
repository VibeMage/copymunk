# GitHub Actions 持续集成与发布演练

创建日期：2026-09-20 · 最后更新：2026-12-25

## 一、各个 workflow 做什么

| workflow | 触发 | 需要 secret | 产出 |
| --- | --- | --- | --- |
| `ci.yml` | 每个 PR、推送 main（纯文档改动除外）、手动 | 否 | 绿灯而已，外加构建日志 artifact |
| `release.yml`：演练 | Actions 页面 Run workflow，跑在分支上或勾着 `dry_run` | 否，配了多少就走多远 | 只有 workflow artifact，**不创建 Release** |
| `release.yml`：正式发布 | Actions 页面 Run workflow，选在标签上并取消勾选 `dry_run` | 是，缺了就**当场失败** | Release 上附 DMG / ZIP / SHA256SUMS.txt |
| `cla.yml` | PR 新开、改说明、重开、推新提交 | 否 | 检查说明里有没有勾选同意 CLA，见第十一节 |
| `old-systems.yml` | 推到 `VibeMage/old-systems**`、手动 | 否 | 旧系统上的截图和每一项过没过，见第十二节 |

`release.yml` 这两条路径的区别是刻意的：**演练**配了什么就跑到哪一步，一个 secret 都没有时也能完整跑一遍；
**正式发布**时签名或公证凑不齐就红给你看，而不是全绿地什么都不发（那样你会以为已经发了）。
`dry_run` 默认勾着，在分支上跑时也一律按演练处理，所以正式发布不是误触能撞上的路径。

**推标签什么都不会触发**：2026-12-25 摘掉了 `v*` 触发，正式包在本机打（见第二节）。

`ci.yml` 的 push 触发带 `paths-ignore`：只改 `art/`、`docs/`、`specs/` 或任何 `.md` 时不会跑。
这个过滤刻意只加在 push 上、没加在 `pull_request` 上——被路径过滤跳过的作业永远不会变成
success，将来若把 `ci.yml` 设成 required check，纯文档 PR 会永远卡在 pending 无法合并。

`ci.yml` 跑五件事：无签名编译 macOS Debug、无签名编译 macOS Release-AppStore、无签名编译 iOS 模拟器
（连带编两个扩展）、无签名编译还没发布的键盘扩展 `CopyoKeyboard`，以及 `swift test --package-path CopyoCore`。不碰任何证书，所以 fork 出去的 PR 也能跑绿。

为什么要单独编一遍 Release-AppStore：只有这份配置带 `APPSTORE` 编译条件，代码里那些 `#if APPSTORE`
分支别的配置根本编不到。不编它，沙盒版的编译错误要等到你本地打上架包时才暴露。

演练路径存在的理由：这个 workflow 在你配齐 secret 之前也能完整跑一遍，用来验证 checkout、Xcode、
编译链路，而不是一个要等六个 secret 都就位才第一次执行的黑盒。它刻意不往 Release 上挂东西——
README 向用户承诺「官方发布均已使用 Developer ID 签名并通过 Apple 公证」，挂未签名的包会当场让这句话变成假的。

`.github/dependabot.yml` 是配套的一小份配置：让 dependabot 每月检查一次这些 workflow 里引用的
action 有没有新版本，有就自动提 PR。它不参与构建，删掉也不影响 CI 跑。

## 二、当前决定：签名留在本地，不配 secret（2026-09-21；2026-12-25 摘掉标签触发）

**结论**：`ci.yml` 保留；`release.yml` 只用手动演练；正式包继续用 `scripts/build-release.sh`
在本机签名公证，手动上传到 Releases。**第三节那六个 secret 不要配**，第五节的开发者后台准备、
第七节的第②③步演练也随之不必做。

决定性的理由只有一条：**在 CI 里签名，必须把 Developer ID 证书的私钥导成 `.p12` 放进
GitHub Secrets。** 那把私钥目前只存在于本机钥匙串里，进了 GitHub 就多出一个不受本人控制的
副本——仓库或账号一旦失守，对方能以本人身份签任何东西。这个风险本身不可接受，不与便利性权衡。
（供应链面也在扩大：2026-09-21 刚把四处 action 引用升到 v7，workflow 能读到 secret 就意味着
任何一个被投毒的 action 都够得着它。）

放弃掉的东西要说清楚，不假装没有代价：产物与 tag 的强绑定没有了（Releases 上的包来自谁的
工作区、对应哪个 commit，只能靠自觉）；换机器或多人发版会卡住；`release.yml` 里那条
tag 与 `MARKETING_VERSION` 的一致性断言也不会再执行。

为什么 `ci.yml` 仍然值得留：这个工程用 `PBXFileSystemSynchronizedRootGroup`（objectVersion 77），
target 的源文件按磁盘目录同步，不在 pbxproj 里逐个登记。于是一个文件可以存在于开发机上、
本地编译一切正常、却从没进过 git——**本地构建结构上发现不了这件事，只有干净 checkout 能**。
2026-09-21 核对 `CopyoWidgets/` 时正是因为这个结构，才必须专门确认磁盘与 git 是否一致。
加上 Release-AppStore 那条（见第一节末尾），`ci.yml` 覆盖的恰好是本地流程够不着的盲区，
而且它不碰任何证书，没有上面那个风险。

**2026-12-25：推标签不再触发 `release.yml`。** 原来 `v*` 触发一直挂着，而在本机发版、上传到 Releases
时会顺带建出标签，于是 v1.3 和 v1.3.1 发版时都自动跑了一遍，两次都失败了：v1.3 那次缺签名密钥，是按设计停下的；
v1.3.1 那次等了 15 分钟没分到 macOS 机器。已发布的安装包都是本机打的，没受影响。
手动 Run workflow 照旧可用，用来验证 checkout / Xcode / 编译链路。

有一个例外：推标签时 GitHub 用的是**标签所指那个提交里**的 `release.yml`。
给摘掉触发之前的旧提交补打 `v*` 标签，仍然会触发一次并失败，不用理会。

**什么情况下该改回来**：需要换机器或多人发版；或者愿意为此专门签发一张**只用于 CI、随时可吊销**
的证书，把风险限定在那张证书上。那时按第三节配 secret、第七节逐步演练，最后在 `release.yml` 的
`on:` 下、`workflow_dispatch:` 之前加回这两行，并把文件开头的说明一起改回来：

```yaml
  push:
    tags: ['v*']
```

**光配齐密钥还不够**，有三处和现在的发版方式对不上（2026-12-25 核对），要先改好：

1. **缺固定文件名的 DMG。** `ci-release.sh` 只产出 `Copymunk-<版本>.dmg`、`.zip` 和 `SHA256SUMS.txt`，
   没有 `Copymunk.dmg`；官网和 README 的下载链接指向 `releases/latest/download/Copymunk.dmg`，
   这样发出来的版本一成为最新版，链接就断了。`release.yml` 的上传清单也要一起加。
2. **Release 已存在时会失败。** `release.yml` 用的是 `gh release create`，同名标签已经有已发布的 Release
   就直接报错退出。现在的做法是先建 Release、由它带出标签，等作业跑到这一步时 Release 一定已经在了。
   要么改成只推标签、由 CI 建 Release，要么改用 `gh release upload`。
3. **Xcode 比本机旧。** `runs-on: macos-latest` 默认是 Xcode 26.6，而且那个镜像里没有 27；本机是 27.3。
   只填 `XCODE_VERSION` 不够，还要把 `runs-on` 换成 GitHub 另设的 `xcode-27` 镜像
   （核对时它默认 27.1，也装有 27.3）。

## 三、需要配置的 secret（你来操作）

> ⚠️ **按第二节的决定，这一节当前不执行。** 下面的内容保留下来，是为了将来真要把签名搬进 CI
> 时不用重新查一遍；现在照着配等于把 Developer ID 私钥送进 GitHub，正是第二节拒绝的那件事。

仓库 → Settings → Secrets and variables → Actions → New repository secret。

| 名字 | 是什么 | 怎么拿 |
| --- | --- | --- |
| `DEVELOPER_ID_CERT_P12_BASE64` | Developer ID Application 证书 **连同私钥**导出的 .p12，再 base64 | 钥匙串访问 → 找到证书 → 右键「导出」→ 选 .p12 → 设一个导出密码 |
| `DEVELOPER_ID_CERT_PASSWORD` | 上面导出时设的那个密码 | —— |
| `PROFILE_APP_BASE64` | `dev.vibemage.Copyo` 的 Developer ID 描述文件（`.provisionprofile`）base64 | 开发者后台 → Profiles → ➕ → Developer ID Application → 选该 App ID → 下载 |
| `ASC_KEY_P8_BASE64` | App Store Connect API key 私钥 `.p8` 的 base64，用于非交互公证 | App Store Connect → 用户和访问 → 集成 → 密钥 → ➕，角色给 Developer 就够 |
| `ASC_KEY_ID` | 上面那把 key 的 Key ID（10 位字母数字） | 同一个页面上列着 |
| `ASC_ISSUER_ID` | Issuer ID（UUID 格式），整个团队共用一个 | 同一个页面顶部 |

只需要**一份**描述文件：macOS 的 Copymunk.app 不内嵌任何扩展（CopyoShareExtension 和 CopyoWidgets
都只属于 iOS 版），所以不存在「一次归档要喂多份描述文件」的情况。

base64 编码在 macOS 上是 `base64 -i 输入 -o 输出`（Linux 上是 `base64 -w0`），workflow 里解码
统一用 `base64 --decode`——macOS 的 `-D` 和 GNU 的 `-d` 互不认。

```bash
base64 -i DeveloperID.p12 -o cert.txt              # 把 cert.txt 的内容整个粘进 secret
base64 -i Copyo.provisionprofile -o profile.txt
base64 -i AuthKey_XXXXXXXXXX.p8 -o key.txt
```

**.p8 只能下载一次**，下完立刻存好。

可选的加固：把这六个 secret 放进一个名为 `release` 的 GitHub Environment 并开 required reviewers，
然后在 `release.yml` 的 `release:` job 下加一行 `environment: release`。这样只有发布作业取得到它们，
误提交进来的 workflow 改动也偷不走。仓库级 secret 不加这行也能正常工作，所以默认没加。

## 四、明文即可、不要放 secret 的东西

仓库是公开的，下面这些标识符早就提交进库了，Team ID 更是嵌在每一个签名过的 app 里、本来就是公开设计。
放进 secret 只会让 YAML 难读，换不来任何安全收益：

- Team ID `9A94W79V84`
- Bundle ID `dev.vibemage.Copyo`
- App Group `group.dev.vibemage.Copyo`
- iCloud 容器 `iCloud.dev.vibemage.Copyo`

## 五、一次性准备（开发者后台侧）

1. **App ID 上的能力**：Identifiers → `dev.vibemage.Copyo` 必须已勾选 iCloud（CloudKit，容器
   `iCloud.dev.vibemage.Copyo`）与 Push Notifications。entitlements 里有这两项而 App ID 没开，
   描述文件根本申请不下来——和 `scripts/build-release.sh` 里 `print_signing_help()` 讲的是同一件事。
2. **证书**：Certificates → Developer ID Application → 下载并装进本机钥匙串 → 在钥匙串访问里导出
   为 .p12，**导出时必须带私钥**（展开证书条目选中那把钥匙一起导，只导证书是没用的）。
3. **描述文件**：Profiles → ➕ → Developer ID Application → 选上面那个 App ID → 下载。
   macOS 的扩展名是 `.provisionprofile`，不是 iOS 的 `.mobileprovision`。
   现在这份「Copymunk Developer ID」到 2044-10-10，先到期的是它绑定的证书：2027-02-01。
   换了证书就要重建描述文件，并同时更新证书和描述文件的 secret。新证书只有账号持有人能建，类型选 G2；
   已经装好的 App 不受影响。日志里打印的「有效期至」只是描述文件的，看不出证书是否到期。
4. **公证密钥**：App Store Connect → 用户和访问 → 集成 → 密钥。

## 六、本地与 CI 的差别

|  | 本地 `scripts/build-release.sh` | CI `scripts/ci-release.sh` |
| --- | --- | --- |
| 归档签名 | 自动签名，Apple Development 身份 | 手动签名，Developer ID 身份 |
| 导出签名 | 手动签名，本机钥匙串里的 Developer ID 证书 | 手动签名，secret 里的 Developer ID 证书 |
| 描述文件 | 归档用的由 `-allowProvisioningUpdates` 申请；导出用 `EXPORT_PROFILE` 指定的、本机已装好的那份 | 归档和导出都用 secret 里的那份 |
| 公证凭据 | App Store Connect API 密钥，读 `~/.appstoreconnect/` | App Store Connect API 密钥，读 secret |
| 日志 | `mktemp`，成功就删，失败时留着并打印路径 | `build/logs/`，上传成 artifact |

本地一列说的是现在的发版命令（见 [`maintaining.md`](maintaining.md#packaging-for-distribution) 的「Packaging for distribution」一节）：
`EXPORT_PROFILE="Copymunk Developer ID" NOTARIZE=1 ./scripts/build-release.sh`。
不带这两个变量时，脚本导出改走自动签名，也不公证。

为什么刻意不合并成一个脚本：无人值守的 runner 上没有本地脚本归档要用的 Apple Development 证书，
它自己也不是已注册的 Mac（归档用的 Mac App Development 描述文件按设备列表签发，要求账号里至少注册过一台 Mac）。
两条路的归档签名、描述文件来源、公证凭据的存放位置、等公证结果的方式和日志策略都不同，硬合并买不到多少复用；而 `build-release.sh` 是你唯一验证过的发版路径，
改坏了不会在 CI 上红，会在下一次发版时红。

代价是两份脚本要一起维护：**产物命名和 DMG 布局是逐字对齐的，改一边记得改另一边。**

## 七、先演练再正式发布

> ⚠️ **按第二节的决定，目前只做第 1 步。** 第 2、3 步依赖第三节那些 secret。

签名、公证和创建 Release 这几步至今没在 GitHub 上跑过。哪天要改回 CI 签名，按这个顺序趟一遍：

1. **什么都没配时**：Actions → Release → Run workflow。走未签名路径，验证 checkout、Xcode、编译链路。
2. **配齐证书和描述文件后**：Run workflow，`dry_run` 勾上、`skip_notarize` 也勾上。验证钥匙串导入、
   描述文件安装、手动签名归档导出这一整条链路，不花公证的等待时间。
3. **配齐 ASC 密钥后**：Run workflow，只勾 `dry_run`。这一步会真的走一遍公证，看看 notarytool 通不通。
4. 三步都绿了，先改好第二节末尾列的三处、加回标签触发，再推标签真发布。注意这一步和前三步不同：
   **secret 没配齐时，作业会在开始构建之前就失败**，不会悄悄产出一个空的 Release。

```bash
# 只在加回标签触发之后有用；现在推标签什么都不会发生
# 先把 project.pbxproj 里的 MARKETING_VERSION 改成要发的版本号并提交，
# 否则 release.yml 第一步的版本一致性断言会把你拦下来
git tag v<版本>
git push origin v<版本>
```

版本号刻意以工程为单一事实来源、由 CI 断言 tag 与它一致，而不是反过来让 CI 用 tag 覆盖工程里的版本号：
否则应用「关于」里显示什么就完全取决于谁推了什么 tag，本地构建和 CI 构建还会给出不同的版本号。

## 八、常见失败与处置

| 症状 | 多半是 | 怎么办 |
| --- | --- | --- |
| 作业卡住不动直到 timeout | codesign 正在弹 GUI 授权框（无 TTY 下不报错，只是挂着） | 检查 `security set-key-partition-list` 那步是否执行、`-k` 传的密码对不对 |
| `No signing certificate ... found` | 临时钥匙串没进搜索列表，或把 login.keychain-db 挤掉了 | 看「导入签名证书」步里 `list-keychains -d user -s "$keychain" $old` 的 `$old` 是否为空 |
| 归档跑到一半 codesign 失败 | 新钥匙串 5 分钟无操作自锁了 | `security set-keychain-settings "$keychain"` 必须不带任何选项 |
| 公证状态 Invalid | entitlements、强化运行时或签名有问题 | 下载 artifact 里的 `notary-log.json`，真正的原因在 `issues[]` 里 |
| `tag ... 与工程里的 MARKETING_VERSION ... 不一致` | 选在标签上运行，而那个提交里的版本号没跟着 bump | 只想演练就改选分支；要发布就改 `project.pbxproj` 提交，删掉旧标签重新打 |
| `找不到 Xcode 26.x*` | 锁了版本而镜像更新把它删了 | 照错误日志里列出的现有版本改 `release.yml` 的 `XCODE_VERSION`，或留空用镜像默认 |
| 在标签上手动运行，很快就红，报「没配置 ...」 | 设计如此：选了标签又没勾 `dry_run` = 正式发布，secret 不齐时当场失败 | 只想演练就勾上 `dry_run`；真要在 CI 发布，先看第二节 |
| 推了标签，`release.yml` 还是跑了 | 标签指向摘掉触发之前的旧提交，用的是那个提交里的旧文件 | 不用理会，见第二节 |
| 在 fork 里这样运行也红 | fork 拿不到上游仓库的任何 secret | 正常现象。想在自己的 fork 里发布，就在 fork 上配一套自己的证书 secret |
| 想让 fork 的 PR 也能签名 | 做不到，也不该做 | fork PR 拿不到 secret、`GITHUB_TOKEN` 也只读，这正是签名/发布与 PR 门禁分成两个 workflow 的原因。**千万别改用 `pull_request_target` 去绕**，那等于在 fork 的代码上下文里交出写权限的 token |

## 九、CI 保证不了的事

免得看见全绿就以为万事大吉：

- **`ci.yml` 不跑界面测试**，真正跑到的测试只有 `CopyoCore` 那个本地包里的那些，
  Mac 应用本体（面板、监听、同步）一行都没覆盖。工程里唯一的测试 target 是 iOS 的 `CopyoIOSUITests`，
  由第十二节的旧系统检查来跑。`Copyo` 和 `Copyo iOS` 两个 scheme 的 `<Testables>` 是空的，对它们跑
  `xcodebuild test` 会直接报 "Scheme Copyo is not currently configured for the test action."。
- **受限 entitlements 与描述文件对不上时，包在别人机器上才会被系统终止**，CI 这边照样全绿。
  发布前请在一台没有开发者证书的 Mac 上真装一次。
- **上架流程不在 CI 里**：`scripts/build-appstore.sh` 仍是本地手动跑，它需要 Apple Distribution +
  Mac Installer Distribution 两张证书，还需要人工确认提审。

## 十、后续可做（不在本次范围）

1. **给 DMG 本身也签名 + 公证 + staple**。现在只有 `.app` 被 staple，用户把它从 DMG 里拖出来离线也能过
   Gatekeeper，所以不阻塞；好处是磁盘映像本身也不再被标记为未识别。代价是多一轮公证往返，
   而且本地脚本和 CI 的产物从此不再等价。
2. **`CURRENT_PROJECT_VERSION` 自动递增**（ROADMAP 里已有独立条目）。顺带一提，现在 macOS 的
   Release-AppStore 配置是 4，其余 11 处都是 1，本来就不齐。
3. **两个 iOS 扩展的 Release 配置缺 `ENABLE_HARDENED_RUNTIME`**。macOS 的直分发包里没有 appex，
   所以不影响本流程，但 iOS 侧将来要走公证路径前必须补上。
4. **把 action 从版本 tag 改成 pin 到 commit SHA**。tag 是可以被重新指向的，pin 到 SHA 更稳妥：
   `gh api repos/actions/checkout/git/ref/tags/v5.0.0 --jq .object.sha`，然后写成
   `actions/checkout@<sha> # v5.0.0`。`.github/dependabot.yml` 对 SHA 和 tag 都能照常升级。

## 十一、协议（CLA）检查

`cla.yml` 只看一件事：PR 说明里那句同意 [CLA](../CLA.md) 的话有没有勾上。那句话由
`.github/pull_request_template.md` 自动带进说明；`cla.yml` 里有一份一字不差的副本，**改一边要改另一边**。
每个 PR 都要勾，所以不用另外维护谁签过的名单。`VibeMage` 和 `dependabot[bot]` 直接通过，日志里会写原因。

2026-12-25 换成了这个做法。之前用机器人收评论签名，靠 `pull_request_target` 启动，而 GitHub 从 2026-12-02 起
默认不让公开仓库用它，那个检查一次都没跑成过；它用的工具也在 2026 年 3 月归档、没人维护了。

**它只是提醒，真正把关的是合并前的核对。** 有两点它管不到：

- 检查用的是 PR 里带的那份 workflow，对方改掉 `cla.yml` 就能让它通过。
- 它不一定会跑：第一次来的贡献者，要先由维护者在 PR 页面上批准；PR 和 `main` 有冲突时，要等冲突解决。
  没有结果，不等于通过。

它也看不出那个框是谁勾的：维护者自己也能改别人 PR 的说明。

**合并外部 PR 之前**：

1. 看说明里那句是不是 PR 作者本人勾的。说明右上角的编辑记录能看到每次是谁改的；
   没有编辑记录，就是作者开 PR 时已经勾好的。
2. 看 PR 的提交列表和 `Co-authored-by`。有别人写的内容就先不合，请那个人自己开 PR 提交那部分并勾选同意。
   维护者自己的 PR 里带了别人的提交时也一样：检查只看开 PR 的人，`VibeMage` 开的会直接通过。
3. 看这个 PR 有没有改 `.github/`。
4. 合并说明里写一行协议版本、谁、哪个 PR、哪天勾的，作为记录留在 git 历史里，例如：
   `CLA 1.0: agreed by <用户名> in #<PR 号> on <年-月-日>`。

## 十二、旧系统检查

`old-systems.yml` 把 App 真的装到旧系统上跑一遍：iOS 18.6（iPhone SE、iPhone 16 Pro、iPad）和 macOS 15，
另外各带一份 iOS 26.2、macOS 26 当对照。新的开发机装不了 iOS 18 的模拟器，GitHub 的 `macos-15` 机器自带。
它不是门禁，一轮约一小时，看排队，封版前跑一次就够。

怎么跑：

- 把要查的提交推到 `VibeMage/old-systems` 开头的分支。推送用的是被推的那个提交里的 workflow，
  里面没有 `old-systems.yml` 的话什么都不会跑，也不报错
- 查更早的提交：workflow 进了 `main` 之后，在 Actions 页面 Run workflow，`ref` 填分支、标签或提交

查什么：

- **iOS**：不带演示数据的首次启动；`LaunchOptions.swift` 里 `-demoScreen` 的每一个取值，浅色深色各一张截图
  （`history-menu` 在 App 里没有对应的动作，改由测试真的长按一张卡片）；
  已有的界面测试；存、搜索、固定、详情、删除、设置每一页、清空历史；粘贴授权点「允许」和「不允许」；
  从 App Store 现在的版本升级，内容、固定、设置还在不在
- **Mac**：面板和设置各页截图、首次启动、快捷键、存、搜索、删除、⌘Z、固定、清空历史、删除所有数据、从 `v1.3.1` 升级

结果在每个作业的 `result-*` 产物里：`results.jsonl` 一行一项，截图在 `shots/`，崩溃日志在 `crashes/`。
结果和构建日志保留 14 天，编好的 iOS 包 3 天，封版要留底就在到期前下载。
「不过」是 App 没做到；「没跑成」是测试自己没走到，不能说明 App 好坏。对照的那份也不过，先怀疑脚本。
iOS 关键流程里的步骤分不了这么细：脚本自己找不到按钮、宿主机没回应 `pbcopy`，也会记成「不过」，要看说明和截图再定。
少跑了测试、中途断了、截图没拍下来，都记「没跑成」，作业是红的。

几处要知道的：

- iOS 的关键流程写在 `scripts/ci/OldSystemChecks.swift`，编译时才临时拷进 `CopyoIOSUITests/`，
  这样用 Run workflow 填 `ref` 时，也能查还没有这个文件的旧提交
- App Store 换了新版本之后，要改 workflow 里旧版的提交号，Mac 那边写死的 `v1.3.1` 也要跟着换
- Mac 的脚本会删掉本机的历史，iOS 的会改模拟器和剪贴板，不在 GitHub 的一次性机器上时都会拒绝运行
- 作业一步都没跑就失败，是 GitHub 的 macOS 机器不够，重跑就行
- 没覆盖的：真机、iCloud 同步（没有签名和账号）、上架配置的沙盒版、iOS 上撤销删除（只查到删掉了）
