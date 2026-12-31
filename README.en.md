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

**Password CSV files are plain text.** Keep them off cloud drives, verify that skipped records still have a secure copy, then remove the exported files. Passkeys, one-time password seeds, cookies and sessions are outside the migration scope. Passwords live in the local macOS Keychain. Encrypted archives depend on that same user’s Keychain. Bookmarks, including URLs in snapshots, are stored as ordinary local files.

### Inspect one password

Unlock **密码库**, search for the account and click its eye icon. Authenticate on your Mac to display one saved password for up to 15 seconds. Moving focus away or clicking **隐藏** hides it sooner. If an import groups multiple passwords under a single website and username, use **查看此行密码** in **冲突** to check one candidate at a time. Pick at most one per account. CSV order does not establish recency. Unresolved rows may be left unchecked while other accounts are imported.

### Optional extensions

Choose **登记本机连接** for each browser under **浏览器连接**. The copy icon next to the browser page address copies the URL for the address bar.

**Moving from an earlier version?** If the browser loads the extension from a numbered folder or from inside the app, select **切换到固定目录** for instructions and load the extension once from the fixed location below. TwinSync keeps the old folders. Future updates use the same location under `~/Library/Application Support/TwinSync Extensions/current/`.

- **Chrome 134+** Click **定位扩展文件夹** in TwinSync. At `chrome://extensions/`, enable developer mode, click “Load unpacked” and select the entire `current/chrome` folder. When switching from an older release, select the new folder without removing the old extension first. Keep developer mode on. [Chrome disables unpacked extensions when you turn it off](https://groups.google.com/a/chromium.org/g/chromium-extensions/c/cTdMVtxxooY).
- **Zen (Gecko 153+)** Click **定位 manifest.json** in TwinSync. At `about:debugging#/runtime/this-firefox`, select `current/zen/manifest.json` as a [temporary add-on](https://extensionworkshop.com/documentation/develop/temporary-installation-in-firefox/). Load it again after restarting Zen.

**Finder didn’t appear?** Click **复制加载路径** on the browser’s card or copy the full path shown there. If the browser is already paired, click **查看安装步骤** to show these options. In the browser’s file picker, press `⇧⌘G`, paste the path, press Return and confirm the selection.

Match the profile codes in the extension pop-up and TwinSync. On first use, or if the code changed during migration, verify the intended browser profile and choose **选择并配对**. Select the toolbar, other bookmarks or both, then confirm and click **保存配对**. If the existing pairing is still valid, go straight to **核对书签**.

If the extension stays on **连接中**, open the browser’s bookmark manager in the intended profile. Complete any browser or system unlock prompt, keep TwinSync open and select **重新连接** in the extension. If the storage warning persists, reload the extension while preserving its data and compare the profile codes again. A timeout never counts as an empty bookmark folder.

The password export shortcut can request a browser’s official settings page. In Chrome, if Accessibility access is already granted and the official export button can be identified, TwinSync can press it once. Authentication, saving, import confirmation and deletion remain under your control. Opening a browser cannot guarantee which profile it will select.

For a first comparison without a baseline, **仅向 Zen 补齐** adds missing bookmarks to Zen after a verified backup of both data types. It uses every library bookmark under the paired roots, regardless of search or source filters. Zen-only items stay in Zen. This mode leaves the library untouched and creates no two-way baseline. To send only a selection from an existing library, use file export.

### Extension updates and rollback

TwinSync 1.1.1 (build 4) includes version 1.0.3 of each extension. The app and extensions have separate version numbers. Under **浏览器连接**, compare the version running in the browser (**浏览器运行**), the files in the fixed folder (**固定目录**) and the version bundled with the app (**随应用提供**). **Check the running version after an update.**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/Images/connections-dark.png">
  <img alt="Sample profiles showing Chrome on 1.0.3 and a legacy Zen extension with no reported version" src="Docs/Images/connections.png" width="100%">
</picture>

In these sample profiles, Chrome has confirmed the new version and Zen still needs a one-time switch. Click the folder icon beside **固定目录** to reveal the correct item in Finder. Load it directly. A separate copy will miss future updates.

**随应用更新** is on by default for registered browsers. TwinSync checks the local app bundle at startup, when a paired extension reconnects and every 30 minutes while the app runs. Extension updates need no separate network request. To update manually, use **检查更新**, then **准备扩展** for a first installation or **更新扩展** for an upgrade.

After an update, TwinSync can ask a paired extension running from the fixed folder to reload while idle. If the old version is still running, finish any pending tasks and choose **请求重载** when available. You may need to reload the extension in the browser.

When preparing the fixed folder for the first time, TwinSync saves verified earlier versions from numbered folders as backups. **备份当前版** saves the files in the fixed folder. **回滚** restores the chosen extension version and pauses automatic updates for that browser. Bookmarks, passwords and pairings stay unchanged. See [extension folders and backups](Docs/设计与恢复.md#扩展目录与旧版本).

### Updates and development

**软件更新** (`⌘,`) checks GitHub Releases every 30 minutes by default. Automatic downloading and idle restart are opt-in. Sparkle validates the signed feed and archive. Bookmarks, credentials and backups stay off the update service.

Use a Mac with full Xcode and a Swift 6 toolchain, Node.js 22+ and Python 3.9+. The local build uses ad hoc signing. The output must be a new path.

~~~bash
git clone https://github.com/cyruss648/twinsync.git
cd twinsync
bash Scripts/check.sh
bash Scripts/build.sh
python3 -I -B Scripts/smoke.py .work/release/TwinSync.app
~~~

[System design and recovery](Docs/设计与恢复.md) · [Browser instructions](Docs/浏览器导入与导出.md) · [Release guide](Docs/发布.md) · [Changelog](CHANGELOG.md)

Original code is available under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option. See [third-party notices](THIRD_PARTY_NOTICES.md).
