<p align="center">
  <img src="Extensions/shared/icon128.png" width="96" alt="双栖图标">
</p>
<h1 align="center">双栖 · TwinSync</h1>
<p align="center">
  在 Mac 上整理多个浏览器的书签和密码。核对差异，每次写回前备份目标。
</p>
<p align="center">
  <a href="https://github.com/cyruss648/twinsync/releases/latest"><img alt="下载 TwinSync" src="https://img.shields.io/github/v/release/cyruss648/twinsync?label=macOS&color=534ddb"></a>
  <a href="https://github.com/cyruss648/twinsync/actions/workflows/ci.yml"><img alt="构建与测试" src="https://github.com/cyruss648/twinsync/actions/workflows/ci.yml/badge.svg?branch=main"></a>
  <a href="LICENSE"><img alt="MIT OR Apache-2.0" src="https://img.shields.io/badge/license-MIT%20OR%20Apache--2.0-117e77"></a>
</p>
<p align="center">
  <a href="https://github.com/cyruss648/twinsync/releases/latest"><strong>下载 macOS 版</strong></a> ·
  <a href="Docs/浏览器导入与导出.md">迁移指南</a> ·
  <a href="Docs/设计与恢复.md">设计与恢复</a> ·
  <a href="CHANGELOG.md">更新记录</a> ·
  <a href="README.en.md">English</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/Images/library-dark.png">
  <img alt="双栖书签资料库，示例中的开发文件夹同时关联 Chrome 和 Zen" src="Docs/Images/library.png" width="100%">
</picture>

在 Chrome 收藏了一篇文章，在 Zen 把它移进「阅读清单」，后来又在 Mac 上删掉了旧副本。下一次整理时，你可能希望更新另一个浏览器，也可能只想保留各自的目录。双栖在本机保留一份资料库，让你按浏览器核对这些改动。

**书签可通过扩展同步新增、移动、改名和删除。密码可以集中维护、按需填入或通过 CSV 迁移。** 浏览器内置密码库中的确认、覆盖和删除仍由你操作。双栖不会在后台持续改写浏览器。

## 安装与试用

需要 macOS 14 或更高版本，支持 Apple 芯片和 Intel Mac。应用界面为简体中文。文件导入与导出无需扩展，也无需注册双栖账号。

1. 在 [GitHub Releases](https://github.com/cyruss648/twinsync/releases/latest) 下载 `TwinSync-版本号-macOS.zip` 和 `SHA256SUMS`，按[发布指南](Docs/发布.md)核对文件。解压后将 `TwinSync.app` 拖入「应用程序」。
2. 打开双栖，在空白书签页点「体验示例」。可以改名、移动、删除和恢复示例书签，退出示例后这些改动即丢弃。也可使用[练习文件](Examples/)体验真实的导入预览。
3. 准备迁移时，在浏览器导出书签 HTML 或密码 CSV。在双栖选择来源和文件，确认配置，预览重复项、冲突与暂缓项，再确认导入。每个浏览器分开处理。
4. 整理后选中要送回的项目，点「导出」。先备份**即将接收内容的那套浏览器配置**，核对差异，再保存文件并在浏览器中导入。最后查看目标浏览器的导入报告和双栖的「回写清单」。

> [!IMPORTANT]
> 发行版采用项目自签名证书，尚无 Apple Developer ID 签名和公证。首次启动可能被 macOS 拦截。请先核验来源与签名，再阅读 [Apple 的打开应用说明](https://support.apple.com/zh-cn/102445)。不要关闭系统安全保护。

## 选择合适的工作方式

| 你想做什么 | 使用方式 | 如何处理删除 |
| --- | --- | --- |
| 合并 Chrome、Zen、Firefox、Safari、Edge 或 Brave 的资料 | 逐个导入 HTML 和 CSV，在双栖中整理，按目标格式导出 | 文件缺项不会触发删除。请按回写清单在浏览器核实旧项 |
| 经常在 Chrome 和 Zen 间切换 | 分别连接两个浏览器，先核对来源，再核对目标 | 首次只补缺。建立对照后，可预览并确认单向或双向的书签删除 |
| 让两个浏览器使用一份登录信息 | 从扩展选择「选择账号并填入」，在 Mac 上核对站点并授权 | 移除双栖里的账号后，浏览器原先保存的副本仍需单独处理 |
| 找回一次写回前的内容 | 在「活动与备份」找到对应浏览器、配置和时间，先备份现状，再取出历史原件 | 浏览器通常会合并或跳过某些条目。需要手动移除多出的内容 |

[六种浏览器的菜单路径和文件格式](Docs/浏览器导入与导出.md) · [直连配置、冲突处理及中断恢复](Docs/设计与恢复.md)

### 核对一条密码

从 1.1.5 起，打开「密码库」就能浏览和搜索网站、用户名，无需解锁。点账号旁的眼睛查看密码。每次只显示一条，15 秒后自动隐藏。点「隐藏」或切换窗口会立即收起。

**首次验证成功后，查看、复制和导出密码共用固定的 10 分钟授权。** 后续操作不会延长时间。点「结束密码授权」（`⌘L`）、锁屏、睡眠或切换用户都会提前结束。扩展每次填入都要单独验证。访问旧钥匙串项目或浏览器备份密钥时，macOS 仍可能另外询问。

**从旧版升级时**，旧库只读，可逐条查看或复制，无法批量导出。请用一份覆盖所有旧账号的完整来源 CSV [建立新版加密库](Docs/浏览器导入与导出.md#从旧版密码库迁移)。旧账号在文件中有不同密码时，必须为该账号选一行。新库采用文件中的密码，并按所选浏览器重建来源清单。旧库与原清单留供旧版应用回退使用，后续修改不会自动带回。

<details>
<summary>查看早期版本的密码库和导入冲突示例</summary>

<img src="Docs/Images/vault-actions.png" alt="密码库每行有一个用于查看密码的眼睛图标" width="816">
<img src="Docs/Images/import-conflicts.png" alt="冲突记录旁的「查看此行密码」和「采用此行」" width="634">
</details>

### 以 Chrome 为准，只迁移一次

**Chrome → 双栖 → Zen 可以全程使用文件，无需扩展。** 已有资料库时，「核对书签」可能把双栖独有的项目写回 Chrome。只想单向迁移时，请按下列顺序操作。

1. 从要迁移的 Chrome 配置导出书签 HTML 和密码 CSV，在双栖分别选 Chrome 为来源并预览。新版库默认按网站和用户名核对，不读取本机密码。「本机已有」默认跳过。若要核对差异，先点「比对本机密码…」，这会清空勾选并重新预览。文件中同一账号有不同密码时，可点「查看此行密码」，每个账号最多勾选一条「采用此行」。确认后会替换本机已有的密码。**导出顺序不能证明哪条更新。**
2. 只选本次核对过的项目导给 Zen。来源筛选也可能包含以前导入的记录，选中整个文件夹还会包含隐藏的子项。**每次生成写回文件前**，先从同一 Zen 配置备份最新的完整书签 HTML 和密码 CSV。导入书签后再迁移密码，需重新备份两类数据。
3. 先导出 Zen 缺少的项目。需要更新已有账号时，在「密码不同」中另行勾选。导入后检查 Zen 的报告和 `about:logins`，浏览器可能保留旧值。文件缺项不会删除 Zen 独有的内容。[查看分步说明](Docs/浏览器导入与导出.md)

### 连接 Chrome 和 Zen

首次连接时，在「浏览器连接」中为 Chrome 和 Zen 分别点「登记本机连接」。卡片中网址旁的复制图标用于复制浏览器内页地址。

#### Chrome 134 及以上

点「定位扩展文件夹」。在 Chrome 打开 `chrome://extensions/`，启用开发者模式，点「加载未打包的扩展程序」（部分版本显示「加载已解压的扩展程序」），选择整个 `~/Library/Application Support/TwinSync Extensions/current/chrome` 文件夹。使用期间请保持开发者模式开启，[关闭后 Chrome 会停用这类扩展](https://groups.google.com/a/chromium.org/g/chromium-extensions/c/cTdMVtxxooY)。

如果 Chrome 已从固定目录加载，无需重装。若仍从按版本号命名的目录或应用包中加载，点「切换到固定目录」查看步骤，直接加载新路径一次即可。双栖会保留旧目录。请直接加载原件，另存的副本无法跟随双栖更新。

#### Zen（Gecko 153 及以上）

**正式安装后，重启 Zen 会保留扩展。** 以下步骤适用于提供 Mozilla 签名 XPI 的 1.2.0 及后续正式版。请先在 [GitHub Releases](https://github.com/cyruss648/twinsync/releases) 核对实际可用版本与附件。Mozilla 通过非公开渠道签名，安装包由项目在 GitHub 分发，无需开发者账号。

1. 在双栖点「在 Zen 中安装…」，核对目标配置并在 Zen 中确认权限。已配对的临时版可直接安装，无需先解除配对。若显示「待配对」且只临时加载过扩展，可先保存网页并完整重启 Zen，然后安装正式版。打开文件后仍需完成浏览器确认。
2. 没看到安装提示时，点「定位 XPI 文件」或「复制 XPI 路径」。在 Zen 打开 `about:addons`，点齿轮 →「从文件安装附加组件…」，选择随应用提供的 `TwinSync-Zen.xpi`。也可选用同一发行页的 `TwinSync-Zen-<扩展版本>.xpi`。[Mozilla 安装说明](https://extensionworkshop.com/documentation/publish/install-self-distributed/)
3. 按下方步骤配对，确认「安装方式」显示「浏览器安装」。若仍显示「临时加载」，完整退出 Zen 并重新打开同一配置，核对扩展是否启用、能否自动重连和实际运行版本。已安装但未连接时，先在扩展内点「重新连接」。

双栖 1.1.x 和未附 XPI 的开发构建可在 `about:debugging#/runtime/this-firefox` 选择「临时加载附加组件」，打开固定目录的 `current/zen/manifest.json`。[临时扩展](https://extensionworkshop.com/documentation/develop/temporary-installation-in-firefox/)随 Zen 退出而卸载。仅更新本机文件不会把临时扩展转为正式安装。

#### 核对路径与配对

**点了定位，没看到访达窗口？** 在对应卡片点「复制加载路径」或「复制 XPI 路径」，也可选中卡片上显示的完整路径自行复制。已配对时可先点「查看安装步骤」。回到浏览器的文件选择窗口，按 `⇧⌘G`，粘贴路径并按回车，核对后确认选择。

回到双栖，对照扩展弹窗和卡片中的配置编号。首次连接或迁移后编号改变时，先确认浏览器配置，再点「选择并配对」。选好目录，勾选确认并点「保存配对」。配对完成后点「核对书签」。第一次建议只选一个范围。浏览器自带的云同步可能把改动传到其他设备。

两个浏览器各有独立的上次核对记录。比如先在 Chrome 新增，依次核对 Chrome 和 Zen 即可带到 Zen。若第二次核对又把 Zen 独有的项目并入资料库，再核对一次 Chrome。遇到两边不同的修改，先看清保留哪一版。

扩展一直显示「连接中」时，先确认对应配置的书签管理器能打开，再点扩展中的「重新连接」。详见[连接排查](Docs/浏览器导入与导出.md#扩展连接排查)。

**仅把资料库缺项补到 Zen。** 首次核对 Zen、还没有双向对照时，切换到「仅向 Zen 补齐」。核对「向 Zen 新增」与「Zen 独有 · 不入库」，完成目标双备份后再写入。这个模式涵盖配对范围内的全部资料库书签，不受资料库页面的搜索或来源筛选限制。它只新增，保留 Zen 现有内容，也不会建立双向对照。要从已有的书签资料库只传指定内容，可用选中导出。

### 更新和回滚扩展

应用与两个扩展独立编号。1.2.0 的源码中，Chrome 和 Zen 扩展均为 1.0.4。**判断更新是否生效，请在配对后查看「浏览器运行」。** 显示「待配对」时，先核对配置编号，双栖暂不采信该连接报告的版本或安装方式。

**Zen 正式安装**由浏览器管理。在 `about:addons` 的扩展详情中保持自动更新开启，Zen 会按自己的检查周期读取 GitHub 上的 `zen-updates.json`，获取并验证适用的更高版本。也可点齿轮 →「检查更新」。应用升级与扩展更新可能在不同时间完成。「随附 XPI」较新时，可点「在 Zen 中更新…」。浏览器版本较新时，请保留该版本。[Mozilla 更新说明](https://extensionworkshop.com/documentation/manage/updating-your-extension/)

「历史版本」可打开 GitHub 发行记录。双栖的目录备份、重载与回滚只作用于 Chrome 和 Zen 临时调试文件，无法更改 Zen 正式安装的 XPI。

**Chrome 固定目录**可对照「浏览器运行」「固定目录」和「随应用提供」三个版本。点「固定目录」旁的文件夹图标即可在访达中选中相应项目。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/Images/connections-dark.png">
  <img alt="双栖 1.1.0 连接示例。Chrome 已报告 1.0.3，Zen 仍在运行未报告版本的旧扩展" src="Docs/Images/connections.png" width="100%">
</picture>

*上图为双栖 1.1.0 的示例配置，Chrome 正在运行 1.0.3。当时的 Zen 卡片展示临时加载流程，未包含正式 XPI 安装入口。*

Chrome 的「随应用更新」默认开启。登记后，双栖在应用启动、已配对的扩展重连及运行期间每 30 分钟核对本机应用包，无需单独联网。也可点「检查更新」，按提示选择「准备扩展」或「更新扩展」。

更新后，双栖会尝试让已配对的托管扩展在空闲时重载。若浏览器仍运行旧版，可在操作结束后点「请求重载」。没有这个按钮或重载未生效时，请在浏览器中手动重新加载。

首次准备固定目录时，双栖会将通过校验的旧版扩展另存为备份。更新前也会备份当前版。「备份当前版」保存固定目录中的扩展文件。「回滚」恢复选定版本，并暂停该目录的自动更新。书签、密码和配对保持不变。详见[扩展目录与旧版本](Docs/设计与恢复.md#扩展目录与旧版本)。

### 密码与备份

<table>
<tr>
<td width="58%" valign="top"><img src="Docs/Images/vault.png" alt="仅显示合成站点和账号的密码库示例"><br><strong>密码库</strong><br>同一站点可以保留多个账号。按协议、主机、端口与用户名识别记录。新版库在本机加密保存密码。</td>
<td width="42%" valign="top"><img src="Docs/Images/backup.png" alt="备份目标浏览器的书签 HTML 和密码 CSV"><br><strong>写回前备份</strong><br>每次生成写回文件、经扩展写入或取出历史原件前，先核验目标的两类数据。</td>
</tr>
</table>

- **密码导出可以由程序发起。** 双栖尝试打开对应的密码管理页。如果已有辅助功能授权且能识别 Chrome 官方导出按钮，还会尝试触发一次「下载文件」。Zen 可在 `about:logins` 继续。浏览器拒绝打开内部页时按界面指引操作。验证身份、保存和最终导入由你完成。
- **每次备份独立保存。** 提供目标配置最新的完整书签 HTML 和密码 CSV。确实为空时需再次确认。双栖加密保存原始字节并读回核对，失败就停止写回。直连还会校验 HTML 是否覆盖所选的实时书签范围。通用文件无法证明来源、时间或密码是否齐全。
- **留意明文文件。** CSV 可被任何能打开它的人读取。使用本机非同步目录。确认导入结果且未导入的记录另有安全副本后，清理所有明文副本。不要上传到 Issue、聊天或网盘。通行密钥、验证码密钥和登录会话不参与迁移。
- **了解本机存储范围。** 网站和用户名可直接读取。新版库分别加密每条密码和包含来源及回写提醒的清单，主密钥由本机钥匙串保管。浏览器备份使用独立密钥，单独复制备份文件无法在另一台 Mac 上恢复。书签、网址和直连快照以普通文件保存。详见[数据与权限](SECURITY.md)。

## 软件更新

在左侧选择「软件更新」或按 `⌘,`。默认每 30 分钟检查一次，可修改间隔或关闭。自动下载、退出时安装和空闲重启默认关闭。空闲重启要求屏幕已解锁、当前没有密码授权、双栖在后台且连续 30 秒没有进行中的操作。也可手动检查或离线查看更新记录。

<details>
<summary>查看软件更新界面</summary>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/Images/updates-dark.png">
  <img alt="更新设置示例，已关闭自动检查，仍可手动检查" src="Docs/Images/updates.png" width="100%">
</picture>
</details>

更新使用 [Sparkle](https://sparkle-project.org/) 和 GitHub Releases。更新清单与安装包均需通过签名校验。检查更新会连接 GitHub，双栖不向更新服务上传书签、账号、密码或备份。

## 从源码构建

需要 macOS、完整 Xcode（Swift 6 工具链）、Node.js 22+ 和 Python 3.9+。首次构建需联网获取 `Package.resolved` 固定的 Sparkle。扩展测试仅使用 Node.js 内置模块。

~~~bash
git clone https://github.com/cyruss648/twinsync.git
cd twinsync
bash Scripts/check.sh
bash Scripts/build.sh
python3 -I -B Scripts/smoke.py .work/release/TwinSync.app
open .work/release/TwinSync.app
~~~

本地构建默认采用临时签名，不附 Zen 正式 XPI。若已有与源码匹配的 Mozilla 签名扩展，可在构建时设置 `TWIN_ZEN_XPI` 指向该文件，核验需要 OpenSSL 3 或更新版本。构建脚本会保留已存在的应用。重新构建时请指定未使用的输出路径。日常使用请优先安装正式版，避免在同一资料库混用不同签名身份。发布维护者可参阅[标签发布与验签](Docs/发布.md)。

## 参与开发

[贡献指南](CONTRIBUTING.md) · [反馈问题](https://github.com/cyruss648/twinsync/issues) · [私下报告安全问题](SECURITY.md)

双栖的原创代码采用 [MIT](LICENSE-MIT) 或 [Apache-2.0](LICENSE-APACHE) 双许可，可任选其一。随包分发的第三方组件保留[各自的许可](THIRD_PARTY_NOTICES.md)。
