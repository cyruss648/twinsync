<p align="center"><img src="Extensions/shared/icon128.png" width="88" alt="TwinSync"></p>
<h1 align="center">TwinSync · 双栖</h1>
<p align="center">One local library for bookmarks and web passwords on macOS.</p>
<p align="center">
  <a href="https://github.com/cyruss648/twinsync/releases/latest">Download for macOS</a> ·
  <a href="README.md">简体中文</a> ·
  <a href="SECURITY.md">Security</a> ·
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/Images/library-dark.png">
  <img alt="The TwinSync sample bookmark library shows the source browsers for each item" src="Docs/Images/library.png" width="100%">
</picture>

Keep the reading list you use in Zen alongside the bookmarks you saved in Chrome. Review additions, conflicts and deletions before applying them. TwinSync runs on macOS 14 or later on Apple silicon and Intel Macs. The current interface is in Simplified Chinese.

## Getting started

Download `TwinSync-<version>-macOS.zip` and `SHA256SUMS` from [Releases](https://github.com/cyruss648/twinsync/releases/latest). Verify the [download and signing certificate](Docs/发布.md), unzip and move `TwinSync.app` to Applications. The project uses its own signing certificate. The app has no Apple Developer ID signature or notarization, so macOS may block the first launch. Review [Apple’s guidance](https://support.apple.com/en-us/102445) and verify the source before deciding whether to open it.

Select **体验示例** on the empty bookmark screen to try an in-memory library. For a real migration, start with a test profile and [synthetic records](Examples/).

| Workflow | What happens |
| --- | --- |
| Import and organize | Export Netscape bookmark HTML or UTF-8 password CSV from Chrome, Zen, Firefox, Safari, Edge or Brave. Choose **导入**, confirm the source and review the preview. Importing a partial file never implies deletion. |
| Send a file back | Choose **导出** and the target. Supply a fresh full HTML and CSV from **that target profile**, even for a bookmark-only operation. Explicitly declare a category empty only when it truly is. TwinSync encrypts both originals, reads them back and compares their bytes before making the output available. |
| Sync bookmarks | Pair Chrome and Zen separately under **浏览器连接**. Review the source first, then the target. The first reconciliation merges items. Later reconciliations use the last verified pairings to detect edits, moves and deletions. Each browser write requires a new backup. |
| Use a password | Select the extension’s fill action for a supported top-level HTTPS sign-in form, confirm the origin and authorize on your Mac. TwinSync never submits the form. Browser-native password store changes require a file import or manual action in that browser. |
| Recover | Under **活动与备份**, pick a profile and time, capture the current state, then retrieve the original file. Import rules vary by browser. The operation cannot roll an entire profile back to a point in time. |

**Password CSV files are plain text.** Keep them off cloud drives, verify that skipped records still have a secure copy, then remove the exported files. Passkeys, one-time password seeds, cookies and sessions are outside the migration scope.

In the 1.1.5 vault, sites and usernames are readable metadata. TwinSync separately encrypts each password and the list of sources and reminders in `passwords-v2.sealed`. The local macOS Keychain holds the master key. Browser backups use a separate key in the same user’s Keychain. Bookmarks and snapshot URLs are ordinary local files. See [storage and permissions](SECURITY.md).

### Inspect one password

Open **密码库** to browse or search sites and usernames without unlocking. Click the eye icon to view one password for up to 15 seconds. Switching windows or clicking **隐藏** hides it sooner.

**Viewing, copying and exporting passwords share a fixed ten-minute window** from the first successful verification. Further actions do not extend it. Select **结束密码授权** (`⌘L`) to end it early. Access also ends when you lock your screen, put your Mac to sleep or switch users. Each browser fill requires fresh approval. macOS may separately request access to older Keychain entries or the browser backup key.

**Upgrading an older vault?** The legacy vault is read-only. You can view or copy individual passwords, but bulk export is unavailable. Select **导入密码** and supply one complete source CSV covering every legacy account. Choose one row for each legacy account with conflicting passwords in the file. **建立新版加密库…** uses the CSV passwords and rebuilds the source list from the chosen browser. TwinSync retains the original vault and reminders for use with the older app. Later changes do not carry back automatically. See [migration steps](Docs/浏览器导入与导出.md#从旧版密码库迁移).

<details>
<summary>See sample accounts and import controls from an earlier version</summary>

<img src="Docs/Images/vault-actions.png" alt="Use the eye icon in the actions column to view one entry" width="816">
<img src="Docs/Images/import-conflicts.png" alt="Preview a conflicting password before selecting the corresponding row" width="634">
</details>

### One-time move from Chrome through TwinSync to Zen

Use files for a one-way transfer. You can skip both extensions. If your library already has bookmarks, **核对书签** can send library-only items back to Chrome.

1. Export bookmark HTML and password CSV from the intended Chrome profile. Preview each file with Chrome as the source. The new vault matches sites and usernames without reading saved passwords. It skips existing accounts (**本机已有**) by default. To check actual differences, use **比对本机密码…** first. This refreshes the preview and clears your selections. If the file contains different passwords for one account, use **查看此行密码** to inspect each candidate. Select **采用此行** for at most one verified row per account. Confirming a replacement changes the local password. CSV order does not establish recency.
2. Select only records you reviewed. A Chrome filter may include earlier imports, and selecting a folder includes its hidden children. Before **each** export to Zen, back up the target profile’s current full HTML and CSV. After importing bookmarks, refresh both backups before transferring passwords.
3. Start with items missing in Zen. To include existing logins whose passwords differ, explicitly choose them under **密码不同**. Check Zen’s import report and `about:logins` for old values it kept. Items absent from the files stay in Zen. See the [migration guide](Docs/浏览器导入与导出.md).

### Optional extensions

Choose **登记本机连接** for each browser under **浏览器连接**. The copy icon next to the browser page address copies the URL for the address bar.

#### Chrome 134+

Click **定位扩展文件夹** in TwinSync. At `chrome://extensions/`, enable developer mode, click “Load unpacked” and select the entire `~/Library/Application Support/TwinSync Extensions/current/chrome` folder. Keep developer mode on. [Chrome disables unpacked extensions when you turn it off](https://groups.google.com/a/chromium.org/g/chromium-extensions/c/cTdMVtxxooY).

Already using this folder? Keep your installation. If Chrome loads the extension from a numbered folder or inside the app, select **切换到固定目录** and load the new folder once without removing the old extension first. TwinSync keeps the old folders. Load the files directly from the fixed location so Chrome can pick up future updates.

#### Zen on Gecko 153+

**A signed installation survives browser restarts.** These steps apply to releases with a Mozilla-signed XPI, starting with the 1.2.0 release format. Check [GitHub Releases](https://github.com/cyruss648/twinsync/releases) for available versions and files. Mozilla signs the add-on through its unlisted channel. TwinSync distributes it through GitHub. Users do not need a developer account.

1. Select **在 Zen 中安装…** in TwinSync. Check the target profile and confirm the permissions in Zen. You can keep the existing pairing when moving from a temporary add-on. If you have only loaded a temporary add-on and see **待配对**, save your work and restart Zen to install the signed version without pairing the temporary copy. Opening the file still requires confirmation in Zen.
2. If no prompt appears, choose **定位 XPI 文件** or **复制 XPI 路径**. Open `about:addons` in Zen, click the gear and choose [Install Add-on From File](https://extensionworkshop.com/documentation/publish/install-self-distributed/). Select the bundled `TwinSync-Zen.xpi` or the matching `TwinSync-Zen-<extension-version>.xpi` from the release.
3. Pair as described below and check that **安装方式** shows **浏览器安装**. If you still see **临时加载**, quit Zen completely and reopen the same profile. Check that the add-on is enabled, reconnects and reports its running version. For an installed add-on that is offline, try **重新连接** in the pop-up first.

TwinSync 1.1.x and developer builds without an XPI can load `current/zen/manifest.json` via “Load Temporary Add-on” at `about:debugging#/runtime/this-firefox`. A [temporary add-on](https://extensionworkshop.com/documentation/develop/temporary-installation-in-firefox/) disappears on restart. Replacing local files alone cannot convert it to a signed installation.

#### Finding files and pairing a profile

**Finder didn’t appear?** Click **复制加载路径** or **复制 XPI 路径** on the browser’s card, or copy the full path shown there. If the browser is already paired, click **查看安装步骤** to show the instructions. In the browser’s file picker, press `⇧⌘G`, paste the path, press Return and confirm the selection.

Match the profile codes in the extension pop-up and TwinSync. On first use, or if the code changed during migration, verify the intended browser profile and choose **选择并配对**. Select the toolbar, other bookmarks or both, then confirm and click **保存配对**. If the existing pairing is still valid, go straight to **核对书签**.

If the extension stays on **连接中**, open the browser’s bookmark manager in the intended profile. Complete any browser or system unlock prompt, keep TwinSync open and select **重新连接** in the extension. If the storage warning persists, reload the extension while preserving its data and compare the profile codes again. A timeout never counts as an empty bookmark folder.

The password export shortcut can request a browser’s official settings page. In Chrome, if Accessibility access is already granted and the official export button can be identified, TwinSync can press it once. Authentication, saving, import confirmation and deletion remain under your control. Opening a browser cannot guarantee which profile it will select.

For a first comparison without a baseline, **仅向 Zen 补齐** adds missing bookmarks to Zen after a verified backup of both data types. It uses every library bookmark under the paired roots, regardless of search or source filters. Zen-only items stay in Zen. This mode leaves the library untouched and creates no two-way baseline. To send only a selection from an existing library, use file export.

### Extension updates and rollback

The app and extensions have separate version numbers. The 1.2.0 source tree uses version 1.0.4 for both extensions. **Check the running version under 浏览器运行 after pairing.** If you see **待配对**, compare the profile codes first. TwinSync waits for pairing before trusting the reported version or installation type.

**Zen manages the signed extension.** Keep automatic updates enabled in the add-on’s details at `about:addons`. Zen checks `zen-updates.json` on GitHub on its own schedule and verifies applicable newer packages. You can also use the gear menu to check for updates. The Mac app and the extension may update at different times. If **随附 XPI** is newer, choose **在 Zen 中更新…**. Keep the browser’s version if it is ahead. See [Mozilla’s update guide](https://extensionworkshop.com/documentation/manage/updating-your-extension/).

**历史版本** opens the GitHub release history. TwinSync’s folder backups, reload requests and rollbacks apply to Chrome and temporary Zen files only. They leave the signed Zen installation untouched.

**Chrome uses the fixed folder.** Under **浏览器连接**, compare **浏览器运行**, **固定目录** and the bundled version, **随应用提供**. Click the folder icon beside **固定目录** to reveal the files in Finder.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/Images/connections-dark.png">
  <img alt="TwinSync 1.1.0 sample profiles showing Chrome on 1.0.3 and a legacy Zen extension with no reported version" src="Docs/Images/connections.png" width="100%">
</picture>

*TwinSync 1.1.0 example with synthetic profiles. Chrome reports 1.0.3. This older Zen card shows the temporary workflow and predates the signed XPI controls.*

**随应用更新** is on by default for Chrome. After registration, TwinSync checks the local app bundle at startup, when a paired extension reconnects and every 30 minutes while the app runs. Chrome extension updates need no separate network request. To update manually, use **检查更新**, then **准备扩展** for a first installation or **更新扩展** for an upgrade.

After an update, TwinSync can ask a paired extension running from the fixed folder to reload while idle. If the old version is still running, finish any pending tasks and choose **请求重载** when available. You may need to reload the extension in the browser.

When preparing the fixed folder for the first time, TwinSync saves verified earlier versions from numbered folders as backups. It also backs up the current version before updating. **备份当前版** saves the files in the fixed folder. **回滚** restores the chosen extension version and pauses automatic updates for that folder. Bookmarks, passwords and pairings stay unchanged. See [extension folders and backups](Docs/设计与恢复.md#扩展目录与旧版本).

### Updates and development

**软件更新** (`⌘,`) checks GitHub Releases every 30 minutes by default. Automatic downloading and idle restart are opt-in. Sparkle validates the signed feed and archive. Bookmarks, credentials and backups stay off the update service.

Use a Mac with full Xcode and a Swift 6 toolchain, Node.js 22+ and Python 3.9+. The default local build uses ad hoc signing and omits the signed XPI. To include a Mozilla-signed XPI matching this source, set `TWIN_ZEN_XPI` to its path before building. Verification requires OpenSSL 3 or newer. The output must be a new path.

~~~bash
git clone https://github.com/cyruss648/twinsync.git
cd twinsync
bash Scripts/check.sh
bash Scripts/build.sh
python3 -I -B Scripts/smoke.py .work/release/TwinSync.app
~~~

[System design and recovery](Docs/设计与恢复.md) · [Browser instructions](Docs/浏览器导入与导出.md) · [Release guide](Docs/发布.md) · [Changelog](CHANGELOG.md)

Original code is available under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option. See [third-party notices](THIRD_PARTY_NOTICES.md).
