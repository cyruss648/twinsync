# 参与双栖开发

欢迎提交可复现的问题、浏览器兼容性记录和改进。涉及资料泄露、误写或签名安全的情况，请使用[私密报告渠道](SECURITY.md)。一般问题可在 [Issues](https://github.com/cyruss648/twinsync/issues) 描述，建议附上应用和浏览器版本、预期结果、实际结果，以及仅用虚构数据就能走通的步骤。

## 本地开发

在安装完整 Xcode 的 Mac 上运行。使用 Swift 6 工具链、Node.js 22 或更新版本及 Python 3.9 或更新版本。首次执行会按锁文件获取 Sparkle。

~~~bash
bash Scripts/check.sh
CONFIGURATION=debug bash Scripts/build.sh .work/dev/TwinSync.app
python3 -I -B Scripts/smoke.py .work/dev/TwinSync.app
~~~

`check.sh` 会执行 Swift 单元测试、Release 编译、扩展测试与离线发布测试。`smoke.py` 使用隔离的用户目录，在内存示例资料库中验证打包后的应用能加载 Sparkle 和显示窗口。脚本要求构建目标不存在，重复构建可换一个新路径。打开开发版前，建议使用独立测试用户，避免与日常版本共用同一份资料库、钥匙串和浏览器连接。

只修改一部分代码时，可先运行下列针对性检查。

~~~bash
swift test --scratch-path .work/build --disable-automatic-resolution --filter SessionTests
node --test Extensions/tests/*.test.mjs
python3 -I -B Scripts/release-test.py
~~~

浏览器扩展的共享实现位于 `Extensions/shared`。只需修改一次共享源码。使用 `bash Extensions/build.sh .work/extensions` 生成两个可加载目录。请勿把运行过的浏览器配置或修改后的已签名应用提交到仓库。

## 检查 Zen 安装包

开发时可用未签名版本临时调试，签名只在发布流程中进行。使用虚构测试资料。先运行 `mkdir -p .work`，并确认目标 ZIP 尚不存在。提交前可用 `python3 -I -B Scripts/zen_package.py build .work/zen-source.zip` 查看送签结果。已签名 XPI 可通过 `python3 -I -B Scripts/zen_package.py verify /path/to/TwinSync-Zen.xpi` 与仓库源码比对。CI 使用同一检查逻辑。请勿上传任何个人配置、凭据、签名密钥或测试用导出文件。需要为新版本发起真实 Mozilla 提交时，遵循[发布说明](Docs/发布.md)。

## 提交前

- 用 [Examples](Examples/) 或自行编造的 `.test` 数据复现。删除 URL 中的真实参数、用户名、文件路径和配置编号。请勿提交密码 CSV、浏览器数据库、备份、签名材料、崩溃原文或未经脱敏的截图。
- 回归测试同时覆盖正常路径、拒绝路径和中断后重新进入。修改写回代码时验证缺少备份、选错目标和过期预览都不会继续。不要根据缺失回执自动重放写入。
- 涉及密码的界面应明确列出授权范围。日志和错误提示不能暴露密码或输入文件原文。新增文件格式时，请补充带引号、换行、重复记录和错误行的用例。
- 说明测试是在模拟对象、隔离浏览器配置还是真实系统上运行。GUI 改动请提供使用合成数据的浅色、深色截图，并检查最小窗口。
- 从 `main` 提交小范围的 Pull Request，说明用户能观察到的变化、验证步骤和已知限制。正式标签由维护者按[发布指南](Docs/发布.md)创建。

提交原创贡献即表示同意以项目的 [MIT 或 Apache-2.0 双许可](LICENSE) 提供相应代码。
