# 第三方声明 · Third-party notices

## Sparkle

TwinSync includes [Sparkle 2.11.1](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.1) for macOS software updates. Sparkle and its bundled components retain their respective copyright notices and license terms. The full [upstream notice](https://github.com/sparkle-project/Sparkle/blob/2.11.1/LICENSE) is copied into every packaged application at `Contents/Resources/Sparkle-LICENSE.txt`.

## Mozilla 扩展签名根证书

[`Scripts/mozilla-addons-public.crt`](Scripts/mozilla-addons-public.crt) 是 Mozilla Corporation 用于正式扩展签名的公开根证书。该文件逐字节复制自 Firefox 源码提交 `17b72f45ebe39e6fa7839f3abeedad01e197e6b8` 中的 [`security/manager/ssl/addons-public.pem`](https://github.com/mozilla-firefox/firefox/blob/17b72f45ebe39e6fa7839f3abeedad01e197e6b8/security/manager/ssl/addons-public.pem)，保留上游 PEM 内容和 LF 换行。文件的 SHA-256 为 `69a98604f9c424d17ede053f68d8265272351aa35d23099b3a8384284309abf0`。

此文件保留上游许可条件。参见 Firefox [许可说明](https://github.com/mozilla-firefox/firefox/blob/17b72f45ebe39e6fa7839f3abeedad01e197e6b8/toolkit/content/license.html.mako)和 [Mozilla Public License 2.0](https://www.mozilla.org/en-US/MPL/2.0/)。双栖的 MIT 或 Apache-2.0 双许可适用于项目自身代码。

发布脚本使用此文件离线核验 Zen 扩展的签名链。证书不含私钥，不会导入系统钥匙串。双栖不会把这份发布工具的证书文件打包进应用或扩展。

## 构建工具与服务

发布时通过 [Mozilla Add-ons API](https://mozilla.github.io/addons-server/topics/api/addons.html) 申请或领取非公开签名，通过 [GitHub Releases](https://docs.github.com/en/rest/releases/releases) 分发应用和签名扩展。离线验签调用构建机上独立安装的 [OpenSSL](https://docs.openssl.org/3.0/man1/openssl-cms/) 命令行工具。应用安装包不附带该工具，也不包含发布账号的凭据。

## 浏览器与商标

Browser names and related trademarks belong to their respective owners. The app asks macOS to display the installed browser’s icon when available. The screenshots use synthetic examples. This project is independent of browser vendors.
