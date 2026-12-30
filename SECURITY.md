# 安全、隐私与问题报告

发现可能泄露资料、导致误写或影响发布安全的问题，请通过 [GitHub 私密报告](https://github.com/cyruss648/twinsync/security/advisories/new) 联系维护者。请提供应用版本、系统版本、浏览器版本、最小复现步骤和合成数据。不要附上原始导出文件、备份、钥匙串内容、真实账号、令牌或包含私人网址的截图。若私密入口不可用，请仅在公开 Issue 请求建立私密联系，不要公开细节。

For a security issue, use [private vulnerability reporting](https://github.com/cyruss648/twinsync/security/advisories/new). Include affected versions and a minimal example with synthetic data. Keep private information, exports, secrets and raw diagnostic files out of the report. Use the latest stable release when confirming a fix.

## 数据放在哪里

| 数据 | 保存方式 | 需要了解的风险 |
| --- | --- | --- |
| 网站密码 | 本机 macOS 钥匙串，服务 `app.twinsync.local.vault` | 使用系统默认访问控制。站点和用户名作为钥匙串属性保存。请保护 Mac 登录账号与钥匙串 |
| 密码回写清单 | `password-reminders.sealed`，CryptoKit AES-GCM 加密 | 清单密钥位于本机钥匙串，资料库锁定时隐藏清单。删除密码后，待核对的站点和账号仍可能留在清单中 |
| 浏览器完整导出备份 | `BrowserBackups/` 内按随机编号保存的加密归档 | 加密密钥与清单密钥分开保管，恢复依赖原 Mac 用户的钥匙串。归档保留原文，因此也可能含备注、验证码字段和无法解析的行 |
| 书签、网址、目录、最近删除、直连对照、操作记录和直连快照 | `state.json` 与 `before-*.json`，普通文件 | 网址可能包含令牌或私人查询参数。目录权限 0700，应用新建文件权限 0600。这些内容没有额外的应用层加密 |
| 收发文件 | 本次专用 `Receipt-*` 目录或你选择的位置 | HTML 和 CSV 都是明文。手动选取的外部源文件不会被自动删除。接收目录仍有文件时会保留供核对 |

以上相对路径位于 `~/Library/Application Support/TwinSync/`。应用请求将其排除在系统备份之外。浏览器原件的加密备份持续保留，直至你单独删除。清空操作记录与直连快照不会删除完整备份。删除应用程序也不会自动清除资料或钥匙串项目。请自行安排安全的独立备份。不要把单独的加密归档当作可跨设备恢复的副本。

**导入、备份与恢复可能涉及明文密码。** 请把文件保存在只有自己能访问的本机非同步目录，勿用电子表格打开。先核对失败、跳过、暂缓和未采用的行是否仍有安全原件，再清理多余文件。写出过程中若应用或系统异常退出，所选目录里可能仍有隐藏的 `.TwinSync-*.part` 临时数据。请先确认输出状态，核实文件归属后再处理。

## 验证与权限

- 访问密码库及敏感操作使用系统身份验证。闲置约两分钟、锁屏、睡眠或切换用户会锁定密码库。锁定会取消后续授权，已经提交到系统或浏览器的操作仍可能完成。应用层锁定无法防御已被控制的系统。
- 复制密码后会标记剪贴板为敏感、临时内容。如果内容未被替换，双栖会在约 30 秒后或锁定时清除。剪贴板管理器或其他程序可能提前读取它。优先使用按需填入。
- 文件迁移无需辅助功能权限。仅在你主动发起密码导出、已有授权并且能核对 Chrome 官方进程、前台页面及目标按钮时，双栖才可能触发一次导出入口。它不读取浏览器原生密码库，不代填系统认证窗口，不尝试绕过浏览器限制。
- 可选扩展使用 `bookmarks` 核对书签，`nativeMessaging` 与本机组件通信，`storage` 保存配置标识，`alarms` 支持连接维护。`activeTab` 和 `scripting` 用于你主动选择的页面。没有全站常驻脚本。填入后网站脚本可能读取输入框内容，请核对地址栏和双栖显示的完整站点。
- 直连组件将浏览器与本机应用间的消息通过当前用户目录中的本地 socket 转发。扩展安装和配对是独立步骤。只加载来源可信的随包扩展。无需直连时，先从双栖移除本机连接，再到浏览器移除扩展。
- 文件同步仅在双栖中启动。浏览器自身的云服务、其他扩展及用户自行复用先前导出的文件均可能在双栖之外变更数据。确认目标配置在备份后没有变化，再执行导入。

## 发布与外部连接

软件更新通过 [Sparkle](https://sparkle-project.org/documentation/publishing/) 访问 GitHub Releases，使用签名更新清单和安装包，禁用系统概况上报。服务器仍可获得正常请求的网络信息。可在「软件更新」关闭定期检查。点击书签、帮助链接或反馈链接时，默认浏览器会访问相应站点。

当前使用项目自签名证书。发布包没有 Apple 公证。为加载内嵌 Sparkle，主进程有 [Disable Library Validation](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.cs.disable-library-validation) 例外。这会放宽整个主进程的动态库签名限制。构建脚本固定 Sparkle 的包内路径，发行流程核对嵌套签名、证书指纹、源码提交号、版本和两个架构。请按[发布指南](Docs/发布.md)独立核对下载来源与签名。
