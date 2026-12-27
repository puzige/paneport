# 完全遮挡时定向投递键鼠

## 0.3.5 混合输入验收

目标是让另一个应用保持前台，两扇普通 Chrome 窗口完全被它遮住，依次在 A、B 的网页和地址栏输入文字。要求前台应用、前台窗口及层级保持不变，非目标网页和遮挡窗口不能收到输入。允许 Chrome 内部切换当前窗口。当前台本身是另一扇 Chrome 窗口或没有点击目标就向它发键时，必须拒绝操作。

本试验直接编译 Paneport 的 DirectInput。通过隔离 Chrome 的私有管道准备场景、读取网页计数，通过辅助功能核对测试地址栏的值和选区。输入不经过调试管道。只在已获授权、无人操作的测试桌面上运行，先在「辅助功能」单独允许构建出的临时程序。

```sh
cd Tests/BackgroundInput
out=../../.build/hybrid
bash build.sh "$out" --hybrid
open -W -n -g "$out/Paneport Hybrid Trial.app" --args --check
open -W -n -g "$out/Paneport Hybrid Trial.app" --args --run
cat "$(getconf DARWIN_USER_TEMP_DIR)io.paneport.hybridtrial.json"
```

确认结果中 `finished` 为 true、`crossWindowKeysBlocked` 为 2、`shieldEvents` 为 0。失败时检查 `failure` 与最后完成的步骤。测试后撤销临时授权并删除临时 App 和报告。配对传输、输入队列和客户端组字接口另由仓库的 `Scripts/test.sh` 验证，常规测试不会操作真实 Chrome。

## 最初的焦点实验

指定 Chrome 主窗口 A，在其他窗口完全覆盖 A 时发送一次普通左键点击和数字 7。A 的输入框应收到一次完整点击、一次按键和一个正确字符。前台应用、窗口顺序、Chrome 当前窗口和网页焦点都应保持不变。窗口 B 和遮挡应用应收到零次输入。单独向 A 投递键盘事件另行记录，检验能否省去先点选 A 的步骤。

这是独立实验。Paneport 正常连接、配对和高性能输入链路均不调用这段代码。

| 场景 | 试验开始时的排列，从前到后 | 用途 |
| --- | --- | --- |
| uncovered | A | 校准输入坐标和按键回执 |
| same-process | B、A | 检查同一进程内的窗口错投 |
| external-two | 独立应用、B、A | 检查前台应用与 Chrome 内部焦点能否同时保留 |
| external-one | 独立应用、A | 排除同一进程的其他窗口影响 |

建立场景和轮次复位时会短暂激活测试应用。测量从遮挡、窗口绑定和焦点基线都成立后开始。测试结束后，若前台仍属于实验，尝试恢复原应用。

## 方法与边界

- 仅测试全新临时配置中的本地 HTML，两个窗口属于同一个 Chrome 主进程。Python 子进程通过专用管道创建页面并读取事件计数。没有网络调试端口，不接受外部 URL、PID 或任意输入，不读取现有浏览器页面。
- 原生路径使用 AppKit 构造带窗口编号的事件，再用 Core Graphics 的 `postToPid` 发往测试进程。将桌面位置减去窗口左上角，按实测坐标系生成鼠标事件。该转换需要在新系统上重新校准。
- `pid` 和 `numbered` 分别测试进程级按键与带窗口编号的按键。`relative` 使用普通点击。`commandRelative` 增加 ⌘ 修饰，页面会收到修饰键，不能当作普通点击。组合试验在点击后发送带窗口编号的按键。`webControl` 单独使用 Chrome DevTools 的 Input 接口做网页对照，不计入原生成功率。
- 持续采样窗口层级、覆盖矩形和点击位置的系统命中窗口，监听前台应用切换，比较试验前后 Chrome 的辅助功能焦点窗口。页面分别计数可信鼠标、键盘、文本和焦点事件。前后焦点比较与离散采样无法排除所有极短变化。
- 只验证普通网页文本框，不代表地址栏、标签、菜单、中文输入法、拖放、滚轮或其他应用。实验记录不包含页面文本或真实窗口标题。

## 运行

需要登录且已解锁的桌面、Chrome、Swift 和 Python 3。测试会占用桌面约 15 至 30 秒。请勿在工作中或无界面的 CI 里运行。未经辅助功能授权时只运行网页对照。可用 `--check` 单独预检权限。

从仓库根目录运行以下命令。只在已授权且专用于测试的环境中执行原生测试。

```sh
cd Tests/BackgroundInput
mkdir -p ../../.build/background-input
out=../../.build/background-input
swiftc -parse-as-library Probe.swift -o "$out/probe"
"$out/probe" --check
"$out/probe" --repeat > "$out/result.json"
/usr/bin/python3 -B report.py "$out/result.json"
```

若需要独立授权，使用 `bash build.sh` 在同一输出目录生成临时应用。仅给该应用授权。通过 `open -W -n -g "$out/Paneport Input Trial.app" --args --repeat` 运行，结果位于 `$(getconf DARWIN_USER_TEMP_DIR)io.paneport.inputtrial.json`。测试后移除辅助功能授权，删除临时程序和结果。

报告退出码 0 表示四种场景的普通点击后键入均通过，1 表示存在验收失败，2 表示试验未完成或缺少原生验证。独立按键、修饰键与网页对照分行展示。离线运行 `/usr/bin/python3 -B test_report.py` 可验证判定逻辑。
