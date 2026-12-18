# EasyMacTool

一款 macOS 菜单栏效率工具：**窗口切换、剪切板历史、系统监控、窗口布局、鼠标与键盘增强、截图录屏**六个模块共用一个常驻入口，按需开启，关闭即零开销。纯 Swift + SwiftUI + AppKit 实现，零第三方依赖。

![platform](https://img.shields.io/badge/platform-macOS%2014.0%2B-blue)
![language](https://img.shields.io/badge/language-Swift%206.0-orange)
![release](https://img.shields.io/badge/release-1.2.2-orange)
![license](https://img.shields.io/badge/license-MIT-green)

<img src="screenshots/switcher-panel.png" width="700" alt="窗口切换面板">

## 功能特性

### 1. 窗口切换器

呼出后以暖色浮动面板平铺展示当前所有可用窗口的**实时缩略图**，鼠标点击与键盘导航都可用。

<img src="screenshots/switcher-settings.png" width="840" alt="窗口切换设置">

- **多快捷键配置**：每个快捷键可独立设置窗口过滤器（最小化/隐藏/空应用）、缩略图尺寸（小/中/大）、释放行为
- **最近使用排序**：按最近激活顺序排列，A→B 切换后下次呼出顺序为 [B, A, C, D]
- **并行捕获**：用 `withTaskGroup` 并行抓取缩略图，配合缓存预填充，无左→右波浪加载动画
- **实时跟随**：打开期间监听应用/窗口/Space 变化，自动刷新列表并保持当前选中项
- **悬停预瞄 + 点击提交**：hover 只显示浅色边框预瞄，点击才真正选中并激活
- **悬停自动选中**：可开启，鼠标悬停直接移动键盘选中项
- **触控板滑动切换**：可开启三指左右滑动呼出；面板已打开时继续滑动切换选中项
- **窗口控制**：聚焦/悬停缩略图时，标题行右侧显示关闭 / 最小化 / 全屏按钮
- **展示模式**：缩略图 / 应用图标 / 标题三种样式
- **大预览面板**：悬停或选中时在另一侧弹出放大预览，不接收鼠标事件、不抢焦点，可关闭
- **状态角标**：可显示 Space 编号、隐藏、全屏、最小化角标
- **标题省略位置**：长标题的省略号可选首 / 中 / 尾
- **多屏支持**：面板出现位置可选活跃屏幕 / 鼠标所在屏 / 主屏幕
- **精确 Space 过滤**：运行时读取每窗口的 Space 成员，私有 API 不可用时回退 on-screen 近似
- **过滤与排序**：全部/活跃/非活跃应用、最近聚焦/字母顺序、全屏与无窗口应用过滤
- **主窗口模式 / 标签页模式**：每个应用只显示一个主窗口，或合并同应用同标题窗口
- **应用占位**：最小化/隐藏/无窗口的应用优先显示最后已知预览，无缓存时显示应用图标

### 2. 剪切板历史

底部贴边浮层展示最近复制内容，支持文本、图片、链接、文件、颜色五类。

<img src="screenshots/clipboard-settings.png" width="840" alt="剪切板设置">

- **焦点默认在卡片**：呼出后 firstResponder 直接是卡片容器，无需点击即可用 `← / →` 切换、`Enter` 复制
- **搜索需主动激活**：点击搜索框或按 `⌘F` 才进入搜索态，避免输入字符意外触发筛选
- **Esc 智能退出**：搜索态按 Esc 清空查询回卡片，卡片态按 Esc 关闭面板
- **富文本保留**：从编辑器复制的代码会保留语法高亮颜色（RTF 渲染）
- **条目编辑**：按类型提供不同能力——文本（粗体/斜体/下划线/删除线）、链接（URL + 标题）、颜色（拾色器与 hex 双向同步）、图片（左右旋转、基于 Vision 主体分割的移除背景），保存后写回历史并落盘
- **分组管理**：可创建多个可命名分组（各配标识色）；删除分组时连带清理组内条目与图片文件
- **类型筛选**：顶部彩色圆点图标分类，一键筛选某类内容
- **搜索**：按标题与内容模糊搜索
- **预览**：悬停 1 秒自动弹起放大预览、右键菜单「预览」、空格键预览
- **自动粘贴**：选中卡片后自动粘贴回前台应用（可关闭）；可开启纯文本粘贴剥掉富文本格式
- **忽略应用**：按 bundleID 忽略指定来源应用（密码管理器等），通过系统文件面板选择
- **链接预览**：显示 host / path / 完整 URL，可直接在浏览器打开；网络策略可配置（关闭 / 手动 / 自动）
- **历史容量**：默认保留 100 条，可配置；支持跨启动持久化（可关闭）

<img src="screenshots/clipboard-card.png" width="640" alt="剪切板卡片">

### 3. 系统监控

实时采样系统指标，菜单栏常驻显示 + 下拉面板详情。默认关闭，开启前零开销。

<img src="screenshots/monitor-settings.png" width="840" alt="系统监控设置">

- **9 类指标**

  | 指标 | 内容 |
  | ---- | ---- |
  | CPU | 使用率 + 温度（按 Apple Silicon 代际自动选择传感器） |
  | GPU | 使用率 + 温度（IOKit `AGXAccelerator` / `IOAccelerator`） |
  | 内存 | 已用/总量 + 内存压力色点（正常/警告/危急） |
  | 网络 | 实时上/下行速率（排除虚拟接口） |
  | 磁盘 | 占用率 + 实时读写速率 |
  | 功耗 | 整机功率、电池电量/循环次数/健康度 |
  | 风扇 | 转速 RPM（多风扇分隔显示，无风扇硬件自动隐藏） |

- **菜单栏指标块**：每项可独立开关（紧凑双行显示，网络为 ↓下行/↑上行），支持拖拽排序，温度单位 °C/°F 可切换
- **下拉面板**顶部展示 CPU、内存与网络趋势，中间分两列显示 CPU 温度、内存、GPU、磁盘占用、功耗和风扇转速。底部的**活动应用内存**列表按应用聚合主进程与 Helper 的物理内存，一屏最多显示 7 个应用，可滚动查看更多，悬停后可请求退出应用。
- **采样**：间隔 1 / 2 / 5 秒可调（默认 2 秒），后台低优先级队列执行，不占用主线程

<img src="screenshots/menubar.png" width="300" alt="菜单栏">

### 4. 窗口布局

通过径向菜单或快捷键排布前台窗口。窗口布局开关控制键盘径向菜单、布局快捷键与拖拽吸附。

<img src="screenshots/layout-settings.png" width="840" alt="窗口布局设置">

- **9 个布局动作**：左/右/上/下半屏、全屏、左上/右上/左下/右下四角
- **径向菜单**：
  - 在「鼠标与键盘 → 按键与手势 → 自定义映射 → 径向菜单」选择触发方式，长按模式默认等待 180 毫秒并保留短按单击
  - 「⌃ Control + 中键」按下即显示：按住 Control，按下滚轮并拖动，松开鼠标键确认；也可点一下中键后继续按住 Control 移动选择，松开 Control 确认，Esc 取消
  - 在「窗口布局 → 键盘径向菜单」中可录制单键、组合键或单独的修饰键。按住显示菜单，松开确认
  - 匹配鼠标径向菜单后会拦截选择期间的滚动，避免误触页面翻动或缩放
  - 菜单出现在鼠标位置：向扇区方向移动即选中对应半屏/四角，移向中心为全屏
  - 纯点击不移动鼠标不触发布局，避免误操作
- **布局快捷键**：左/右/上/下半屏 + 全屏 5 项可独立录制（默认未绑定，录制后立即生效，自动与其他功能快捷键做冲突校验）
- **拖动吸附**：拖动窗口到屏幕边缘/角落时实时显示目标区域预览浮层，松开即吸附；独立开关，关闭时不安装全局鼠标监听
- **权限可见化**：缺少辅助功能权限时，触发中键或布局快捷键会弹提示并引导授权；授权完成后自动重建全局监听，无需重启
- **多屏支持**：径向菜单在鼠标所在屏幕生效；坐标系以主显示器为基准，副屏（含负坐标排列）不串屏

<img src="screenshots/radial-menu.png" width="150" alt="径向菜单">

### 5. 鼠标与键盘

把鼠标按键、滚轮与键盘按键重新映射为任意动作。**默认关闭**，关闭时不安装事件监听、不拦截任何输入。

<img src="screenshots/mouse-settings.png" width="840" alt="鼠标与键盘设置">

- **按键与手势映射**
  - 触发方式：单击 / 长按 / 上滑 / 下滑 / 左滑 / 右滑 / 按住上滚 / 按住下滚 / 键盘按键
  - 「先按住的鼠标键」用于侧键等鼠标组合；键盘修饰键支持 Control、Option、Shift、Command 与 fn，两项可组合使用
  - Control、Option、Shift、Command 可分别指定「不限左右 / 左 / 右 / 左右同时」；快捷键录制保留实际按下的一侧，旧配置仍匹配任一侧
  - 动作覆盖 40+ 项：窗口面板、剪贴板历史、径向菜单、后退/前进、调度中心、应用窗口一览、上下个桌面、显示桌面、启动台、缩放/全屏/最小化/关闭/隐藏窗口、各类鼠标点击、滚动方向、缩放、查询、切换输入法、媒体与音量、亮度与键盘背光、锁屏/息屏/睡眠/注销、发送快捷键、打开应用、打开文件夹。选择「打开文件夹」后可在访达中指定目录。
  - 每条规则可单独设定是否允许连发、是否在执行前先激活指针下的应用
- **设备示意图**：在 MX Master 3 系列示意图上点击按键即可筛选对应规则，再次点击或选「全部映射」恢复完整列表；其他设备回退到通用示意
- **双滚轮**：主滚轮与横滚轮（拇指轮）可分别选择左右修饰键，切换滚动方向、临时调速或在平滑模式下缩放。
- **滚动与指针**：平滑滚动、加速、垂直/水平反向、水平滚轮模式（水平滚动 / 垂直滚动 / 应用缩放 / 执行动作）、垂直与水平滑条、增益与滤波、惯性/刹车时长、指针速度与加速度、修饰键临时增速
- **全局手势参数**：触发距离、普通长按等待、连发间隔、滑动手势期间固定指针、拖动平移保留惯性 / 反转方向
- **键盘映射**：把物理按键替换为其他按键或动作，支持「双向替换」（A→B 同时 B→A 互逆）
- **设备管理**：`IOHIDManager` 枚举设备，支持的设备可做接收器配对与按键功能写入；扩展键 6–31 可展开查看
- **按应用配置**：为单个 app 建立例外配置（暂停增强、指针下应用激活策略、继承或覆盖全局按键/键盘/滚动规则）
- **诊断与备份**：事件速率、最后触发动作、中键计数、冲突检测与恢复次数；配置支持导入 / 导出 / 还原上一版

<img src="screenshots/mapping-editor.png" width="440" alt="映射编辑器">

### 6. 截图录屏

全局快捷键呼出的截图、录屏与图片工具链，标注编辑器内可直接进入长截图流程。

<img src="screenshots/capture-settings.png" width="840" alt="截图录屏设置">

- **区域/窗口截图**：悬停识别窗口，Retina 原生像素输出
- **完整标注编辑器**：矩形、椭圆、箭头、画笔、高亮、马赛克、序号、文字、撤销/重做、保存、确认
- **录屏**：选区录制 MP4，可选麦克风与系统音频，停止后保存到指定目录
- **长截图**：编辑器工具栏点「长截图」→ 选「自动滚动 / 手动滚动」→ 沿用当前选区开抓 → 按任意键停止后裁剪 → 回编辑器标注；自动模式需要辅助功能权限，缺权限时申请授权并中止本次自动滚动
- **图片合并**：多图合并后进入编辑器继续标注
- **钉图**：截图或剪贴板图片置顶悬浮，支持拖动、缩放、复制、重新编辑；外围深色描边（窗口阴影）为设置项，默认关闭，切换后已钉住的图片即时生效
- **贴图选字**：钉住后自动在本机识别，直接拖选并按 `⌘C` 复制，`⌘A` 全选。拖空白处或按住空格移动贴图，`Esc` 先清除选区，再关闭。工具栏可分别复制全部文字和图片
- **识别偏好**：在「截图录屏 → 贴图」中可关闭自动识别、设置划选后自动复制或切换识别引擎。默认优先使用系统实况文本，不可用时使用 Vision
- **取色器**：系统取色并复制 `#RRGGBB`
- **工具栏布局**：编辑器工具栏可自定义顺序与可见项

<table>
  <tr>
    <td><img src="screenshots/capture-toolbar.png" width="420" alt="截图操作栏"></td>
    <td><img src="screenshots/pin-toolbar.png" width="200" alt="贴图操作栏"></td>
    <td><img src="screenshots/recording-hud.png" width="220" alt="录屏控制栏"></td>
  </tr>
  <tr>
    <td><img src="screenshots/long-capture.png" width="420" alt="长截图预览"></td>
    <td colspan="2"><img src="screenshots/toolbar-editor.png" width="420" alt="工具栏自定义"></td>
  </tr>
</table>

### 7. 权限诊断

设置页「权限」显示签名身份与 cdhash、各项权限的当前状态与转变时间、记录失配判定，并支持一键重置与重启应用。

<img src="screenshots/permissions-settings.png" width="840" alt="权限设置">

- **状态快照**：辅助功能、屏幕录制、麦克风三项的实时状态
- **失配判定**：系统设置显示已授权但 API 返回未授权时，直接给出可执行的处置方式
- **自动恢复**：权限补齐后自动重建 `CGEventTap` 与各全局监听，无需重启

### 深色外观

所有窗口、浮层与设置页跟随系统外观，深色模式下重新计算描边与阴影。

<table>
  <tr>
    <td><img src="screenshots/switcher-panel-dark.png" width="420" alt="深色窗口切换面板"></td>
    <td><img src="screenshots/mouse-settings-dark.png" width="420" alt="深色鼠标与键盘设置"></td>
  </tr>
</table>

## 配置与本地数据

从「关于」打开 `~/Library/Application Support/EasyMacTool/`。退出软件后，可按模块备份、移动或清理目录。删除整个模块会重置其配置或清除历史，建议先移出确认。

| 目录 | 用途 |
| --- | --- |
| Settings | 设置窗口的通用配置、快捷键和各功能开关 |
| MouseKeyboard | 按键映射、设备偏好、滚轮、键盘和恢复副本 |
| Capture | 截图、贴图文字、编辑器工具栏和录制偏好 |
| Clipboard | 历史记录与图片，可从「剪切板」页直接打开 |
| Permissions | 已提示、上次验证等状态，实际授权由 macOS 管理 |
| Recording Recovery | 录屏异常结束时需要找回的文件 |
| Backups/Pre-1.2.2 | 首次迁移前的旧偏好与鼠标配置镜像，确认无需回退后可清理 |

升级会先备份旧配置，写入并校验后再移除相应的旧偏好。未使用的模块无需提前建目录。macOS 管理的窗口位置、授权、崩溃日志，以及自己选择的截图和录屏输出目录保持原位。

## 默认快捷键

| 功能             | 快捷键        |
| ---------------- | ------------- |
| 窗口切换（正向） | `⌘ + Tab`     |
| 窗口切换（反向） | `⌘ + ⇧ + Tab` |
| 剪切板历史       | `⌘ + ⇧ + V`   |
| 设置             | `⌘ + ,`       |
| 退出             | `⌘ + Q`       |
| 截图             | 未设置（需录制） |
| 录屏             | 未设置（需录制） |
| 停止录屏         | 未设置（需录制） |
| 取色器           | 未设置（需录制） |
| 钉住剪贴板图片   | 未设置（需录制） |
| 图片合并         | 未设置（需录制） |
| 径向菜单（鼠标） | 启用鼠标与键盘后长按中键，映射可改 |
| 径向菜单（键盘） | 在窗口布局中录制单键、组合键或左右修饰键 |
| 布局快捷键       | 未设置（需录制） |

所有快捷键均可在设置中自定义。剪切板面板内：

| 操作               | 按键                  |
| ------------------ | --------------------- |
| 切换选中卡片       | `← / →` / `↑ / ↓`     |
| 复制并粘贴选中卡片 | `Enter`               |
| 预览/关闭预览      | `Space`               |
| 切换到搜索框       | `⌘F` 或 点击搜索框    |
| 退出搜索回卡片     | `Esc`（搜索态）       |
| 关闭面板           | `Esc`（卡片态）/ 点击外部 |

切换器面板内：

| 操作               | 按键                  |
| ------------------ | --------------------- |
| 切换选中窗口       | `Tab` / `⇧Tab` / `← →` |
| 打开选中窗口       | `Enter` 或释放修饰键    |
| 关闭选中窗口       | `⌘Q`                  |
| 最小化选中窗口     | `⌘W`                  |
| 取消               | `Esc`                 |

## 系统要求

- macOS 14.0（Sonoma）或更高
- Apple Silicon / Intel 通用

## 系统权限

应用需以下三项系统权限方能完整工作。权限请求**按顺序**触发，避免系统弹窗冲突：

1. **辅助功能（Accessibility）**：`CGEventTap` 拦截全局快捷键与 Accessibility API 操控窗口（切换/布局/拖拽吸附）必需
2. **屏幕录制（Screen Recording）**：`SCShareableContent` 抓取窗口缩略图必需（macOS 15+ 静默失败，首次调用即便抛错也会注册 app 到 TCC 列表）
3. **麦克风（Microphone）**：仅在录屏勾选麦克风音轨时需要；Hardened Runtime 下必须由 entitlement 声明，否则系统既不弹窗也不会在设置列表中建立记录

> 注意：App Sandbox 已禁用，否则无法使用 `CGEventTap` 与 Accessibility API。无需「输入监控」权限——辅助功能授权已完整覆盖鼠标/键盘改写所需的全局事件监听。

## 性能与资源

- 剪贴板捕获关闭时停止轮询定时器；开启时按 0.5s / 1.5s 自适应频率轮询
- 切换器打开期间的实时刷新只补拍缺失预览，不重复抓取已有缩略图
- 图片与图标缓存均设字节/数量上限，系统内存压力或热状态变化时自动收紧
- 系统监控与窗口布局默认关闭，关闭状态不采样、不安装全局事件监听
- 鼠标与键盘模块默认关闭，关闭时不创建 `IOHIDManager`、不拦截事件；窗口拖拽吸附同样是独立开关
- 网络链接预览有 6s 超时、512KB HTML / 256KB 图标截断，不缓存到磁盘

## 安装与使用

### 下载预编译版本

1. 从 [Releases](https://github.com/wanderingdever/easy-mac-tool/releases) 下载 `EasyMacTool.zip` 与 `EasyMacTool.zip.sha256`
2. 校验后解压，将 `EasyMacTool.app` 拖入 `/Applications/` 目录

   ```sh
   shasum -a 256 -c EasyMacTool.zip.sha256
   ```

3. 产物使用 `Apple Development` 开发签名、未做公证，首次启动需在「系统设置 → 隐私与安全性」中允许打开
4. 启动后按提示依次授权：辅助功能 → 屏幕录制（录屏需要麦克风时再授权麦克风）
5. 菜单栏出现「E」图标即表示运行中

### 从源码构建

```sh
git clone https://github.com/wanderingdever/easy-mac-tool.git
cd easy-mac-tool
./script/build_and_run.sh
```

或手动构建：

```sh
xcodebuild \
    -project EasyMacTool.xcodeproj \
    -scheme EasyMacTool \
    -configuration Release \
    -destination 'platform=macOS' \
    build
```

构建产物位于 `~/Library/Developer/Xcode/DerivedData/EasyMacTool-*/Build/Products/Release/EasyMacTool.app`。

### 打包发布

```sh
./script/release.sh          # 签名构建 + dist/EasyMacTool.app + zip + SHA-256
./script/release.sh --verify # 额外启动产物做冒烟验证（要求 app 未在运行）
```

脚本要求本机存在 `Apple Development` 签名身份（Team `P6CRPNUN2U`），并会：

- 以现有 `dist/EasyMacTool.app` 的叶子证书指纹锁定本次签名身份，签错身份直接失败
- 校验 `TeamIdentifier`、hardened runtime、bundle id 与 entitlements
- zip 往返解压比对、`shasum -c` 校验，旧产物备份到 `dist/backup/<时间戳>/`
- 任一步失败自动回滚，不会留下半成品发布目录

## 技术栈

| 领域         | 技术                                                                 |
| ------------ | -------------------------------------------------------------------- |
| UI           | SwiftUI（视图层）+ AppKit（窗口/事件/面板），自绘暖白橙自适应外观      |
| 全局快捷键   | `CGEventTap` + `.cgSessionEventTap`（捕获虚拟键盘，含健康自愈重建）  |
| 鼠标/键盘改写 | `CGEventTap` 拦截 + 事件重放；`IOHIDManager` 枚举设备、`IOHIDDeviceSetReport` 写入设备参数 |
| 窗口枚举     | Accessibility API（`AXUIElement` / `AXObserver`）                    |
| 窗口布局     | Accessibility API 写入位置/尺寸，写完回读校验并做最小尺寸锚点修正    |
| 窗口捕获     | `ScreenCaptureKit`（`SCShareableContent` / `SCStream`）              |
| 长截图拼接   | 事件驱动抓帧（监听滚轮/滚动条）+ Vision 重叠检测去重                 |
| 系统监控     | SMC（`AppleSMC` user client）、IOKit（GPU/磁盘）、`host_statistics`  |
| 进程内存     | `proc_listallpids` / `proc_pid_rusage`（按应用聚合物理内存）         |
| 权限诊断     | 签名 cdhash、`AXIsProcessTrusted`、`SCShareableContent`、`AVAuthorizationStatus` 快照 |
| 状态持久化   | `UserDefaults`（JSON 序列化，防抖写入）                              |
| 模块联动     | Combine 订阅设置变更，各功能即时启停                                 |
| 应用跟踪     | `NSWorkspace.didActivateApplicationNotification`                     |
| 应用图标     | Run Script 阶段 `actool` 编译 Assets.xcassets 并注入 `Assets.car`     |

## 项目结构

```
EasyMacTool/
├── EasyMacTool/
│   ├── AppKit/
│   │   ├── OverlayPanel.swift                  # 切换器透明面板
│   │   ├── OverlayPanelController.swift        # 面板位置/选择/激活
│   │   ├── SwitcherPreviewPanel.swift          # 切换器大预览浮层
│   │   ├── SnapPreviewPanel.swift              # 拖动吸附目标预览浮层
│   │   ├── ClipboardPanelController.swift      # 剪切板浮层窗口
│   │   └── ClipboardItemEditorController.swift # 剪切板条目编辑器
│   ├── Models/
│   │   ├── AppSettings.swift                   # 全局设置（持久化 + 冲突校验）
│   │   ├── ShortcutConfig.swift                # 单个快捷键配置
│   │   ├── MouseProfile.swift                  # 鼠标/键盘映射配置（全局 + 按应用例外）
│   │   ├── WindowItem.swift                    # 窗口元数据
│   │   ├── RadialKeyTrigger.swift              # 键盘径向菜单和左右修饰键匹配
│   │   ├── WindowLayoutAction.swift            # 9 个布局动作
│   │   ├── CaptureSettings.swift               # 截图录屏设置
│   │   ├── ClipboardItem.swift                 # 剪切板条目（RTF/图片/链接）
│   │   └── ClipboardGroup.swift                # 剪切板分组
│   ├── Services/
│   │   ├── HotkeyManager.swift                 # CGEventTap 快捷键分发
│   │   ├── MouseCenter.swift                   # 鼠标/键盘模块总控与配置持久化
│   │   ├── MouseRouter.swift                   # 事件路由（规则匹配 → 动作派发）
│   │   ├── MouseActions.swift                  # 40+ 动作实现
│   │   ├── MouseScrolling.swift                # 平滑滚动 / 指针加速配置
│   │   ├── MouseDevices.swift                  # IOHIDManager 设备枚举与参数写入
│   │   ├── ReceiverPairing.swift               # 无线接收器配对
│   │   ├── PhysicalKeys.swift                  # 物理按键映射
│   │   ├── TCCDiagnostics.swift                # 权限快照 / 失配判定 / 重置
│   │   ├── WindowEnumerator.swift              # AX 枚举窗口 + 最近使用排序
│   │   ├── ScreenCaptureManager.swift          # 并行窗口缩略图捕获
│   │   ├── ClipboardManager.swift              # 剪切板监听 + 历史存储
│   │   ├── SystemMonitor/                      # 系统监控（SMC/IOKit/采样调度）
│   │   └── WindowLayout/                       # 布局（AX 写入 / 径向 / 拖动吸附 / 分区解析）
│   ├── Capture/                                # 截图录屏与长截图引擎
│   ├── Views/
│   │   ├── SwitcherOverlayView.swift           # 切换器主视图
│   │   ├── SwitcherPreviewView.swift           # 切换器大预览
│   │   ├── ClipboardOverlayView.swift          # 剪切板主视图
│   │   ├── MenuBarView.swift                   # 菜单栏下拉（监控面板 / 退出）
│   │   ├── DesignTokens.swift                  # 配色与排版令牌
│   │   ├── WindowLayout/                       # 径向菜单拨盘 + 吸附预览
│   │   └── Settings/                           # 设置窗口各导航页
│   ├── Assets.xcassets/                        # 应用图标与设备示意图
│   ├── EasyMacToolApp.swift                    # @main 入口 + AppCoordinator
│   ├── Info.plist                              # 自定义（版本号继承 build setting）
│   └── EasyMacTool.entitlements
├── EasyMacToolTests/                           # 单元测试（策略/几何/输入/外观/回归）
├── screenshots/                                # README 截图
├── script/
│   ├── build_and_run.sh                        # 构建并运行
│   ├── release.sh                              # 签名构建 + zip + SHA-256 + 校验
│   ├── dump_windows.swift                      # 窗口枚举调试工具
│   └── generate_app_icon.swift                 # 生成 AppIcon.icns
└── EasyMacTool.xcodeproj
```

## 设计理念

- **预瞄与提交分离**：hover 只做视觉预瞄，点击/释放才提交动作，避免误操作
- **自绘自适应外观**：暖白橙配色统一八个设置页与所有浮层，深浅色与高对比度下重新计算描边和阴影
- **小而美**：零第三方依赖，最终产物约 6 MB
- **零开销默认**：系统监控、窗口布局、鼠标与键盘默认关闭，关闭时不监听、不采样
- **配置安全**：设置解码失败时先把原始 JSON 备份到独立 key 再回落默认值，避免一次异常读取就把用户配置覆盖掉

## 已知限制

- macOS 15+ 屏幕录制权限首次请求可能静默失败，需在「系统设置 → 隐私 → 屏幕录制」手动启用
- 最小化/隐藏窗口无法实时捕获，只显示最后已知预览；无缓存时显示应用图标
- CPU/GPU 温度依赖 SMC 传感器键，部分机型读数缺失时显示 `--`
- 暂不支持 iCloud 同步与跨设备剪切板
- 发布产物为 `Apple Development` 开发签名、未经公证，其他机器首次打开需手动允许；开发签名每次构建会改变 cdhash，若系统设置显示已授权但功能仍不可用，用设置页「权限」的一键重置

## 第三方组件

部分截图、标注、录屏与长截图实现包含第三方开源代码，来源与许可明细见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 许可证

MIT License © wanderingdever
