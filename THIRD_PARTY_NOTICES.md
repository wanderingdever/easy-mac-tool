# Third-Party Notices

EasyMacTool 部分功能模块移植自以下开源项目，特此声明来源与许可。各上游项目的完整许可文本见 `Licenses/` 目录。

## capcap（截图、标注、录屏、贴图、取色器等工具链）

- 来源：[capcap（MIT）](https://github.com/capcap-dev/capcap)
- 许可证：MIT License
- 移植范围：区域/窗口截图、标注编辑器、录屏、图片合并、钉图、取色器等工具链代码。
- 说明：本项目 README「1.5 截图录屏（移植自 capcap）」有对应归属描述。

## MustangYM/LongScreenShot（长截图滚动拼接引擎）

- 来源：[MustangYM/LongScreenShot](https://github.com/MustangYM/LongScreenShot)
- 许可证：Apache License 2.0（完整文本见 `Licenses/LongScreenShot-APACHE-2.0.txt`）
- 移植范围：`EasyMacTool/Capture/LongCapture/LongCaptureService.swift`（SCStream 连续采集、帧匹配、画布拼接与预览），含基于其源码的缺陷修复（文件中以 `EAS-` 注释标记，便于与上游 diff 对照）。
- 修改说明：在移植版基础上修正了抓帧触发对滚轮事件的硬依赖、将"已到底"终态锁改为可逆软提示、增加接缝重复行检测等，改动均以 `// EAS-` 注释标注。

---

本项目自身代码采用 MIT License（见根目录 LICENSE）。
