# 窗口发现与逐窗授权

以下规则适用于配对设备的「应用与窗口」。文末列出回归检查项。

## 从候选窗口到共享目录

1. 共享端先检查共享开关、设备访问方向和录屏权限。任一条件缺失，窗口通道都不返回标题、预览或视频。
2. 用 ScreenCaptureKit 枚举屏上普通应用的第 0 层窗口，用 Core Graphics 复核进程、窗口号和位置尺寸。排除 Paneport 自身、敏感应用、系统界面及已识别的非普通面板。两份快照不一致时跳过该项。
3. Chrome 还须通过 JavaScript for Automation（JXA）确认对应的浏览器窗口为普通、非隐私窗口。自动化被拒、模式未知或归属有歧义时隐藏该项，通用路径不得重新收录。其他应用独立处理。
4. 对已通过筛选的窗口，辅助功能（AX）不可用或无法安全操控时，只提供只读访问。若 AX 明确识别出受排除的面板，仍应隐藏。AX 缺失时无法完整识别面板，只读仍会披露标题和画面。与同一应用的有标题窗口完全同框、又没有独立 AX 证据的无标题图层会被保守隐藏，这可能漏掉无标题普通窗口。

## 身份与权限

共享端按设备和目录快照记录应用标识、窗口号与权限。原生窗口另绑定进程实例。应用分组只选择快照中的窗口，后续新窗不自动加入。预览只授权单帧，显式选择后才允许对该窗开流。选择、开流和控制前复核绑定，进程重启、窗口替换或撤权时让旧授权失效，不能凭标题或原位置接续。

| 能力 | 允许的行为 | 限制 |
| --- | --- | --- |
| 只读 | 预览、选中后查看单窗实时画面、本地缩放、停止查看 | 不发送键鼠，不授予弹窗访问，不激活、移动、调整、还原或关闭远端窗口 |
| 可控制 | 只对已核准目标进行布局和输入 | 前台操作核验焦点、遮挡及弹窗归属。后台输入仅限共享端另行开启且所选全部为普通 Chrome 窗口 |

共享端独立拒绝越权命令。混选时逐窗判断，一扇可控窗口的权限不传给另一扇。权限恢复后须刷新并重新选择才能升级。只读约束限于窗口通道，独立登录的 macOS 屏幕共享会话有自己的权限。

## 同框窗口与输入

AX 绑定可选用私有符号 `_AXUIElementGetWindow` 精确比对窗口号。符号不可用时，仅在同一进程内 AX 与 Core Graphics 的位置尺寸双向唯一匹配时建立控制绑定。若读到的编号冲突，拒绝该绑定。两窗完全重合时，已独立核准的窗口仍可按窗口号只读采集。禁止仅凭最近位置、标题或枚举顺序猜测控制目标。

画面使用单窗过滤，关闭自动包含子窗。可控窗口的弹窗须另行核验归属并短时授权。前台指针按当前布局映射，拒绝越界、被遮挡或弹窗已失效的点击。后台 Chrome 输入须复核目标和点击后的焦点，失败时停止，不向系统全局重发。

本设计不引入逐窗虚拟显示器、整屏裁剪回退、自动跟随新窗口或通用后台输入。

## 验收矩阵

| 场景 | 应观察到的结果 |
| --- | --- |
| 未配对、关闭共享、撤销访问或录屏权限 | 拒绝新请求，已有窗口授权失效 |
| 录屏允许、AX 不可用 | 合格普通窗口可预览和观看，伪造控制命令也不能改变远端布局、焦点或输入 |
| Chrome 普通窗与隐私窗并存、自动化被拒 | 仅展示已证实的普通窗。无法核准时隐藏 Chrome 项，其他应用仍可用 |
| 同进程同框两窗、私有符号缺失或返回冲突编号 | 无法精确区分时不得控制，分别核对画面，不能串窗 |
| 只读与可控窗口混选、弹窗遮挡或焦点切换 | 只读窗无输入和弹窗，失效点击不穿透，键盘不转投另一窗口 |
| 原进程重启、原位置开新窗或权限恢复 | 旧请求不能操作替代窗口，只读窗不自动升级 |

## 设计参考

- DeskMelt [`2498f90`，MIT](https://github.com/Nihondo/DeskMelt/blob/2498f90ee8ca476e099125fccd2b0825845bf18a/LICENSE) 的[窗口目录](https://github.com/Nihondo/DeskMelt/blob/2498f90ee8ca476e099125fccd2b0825845bf18a/Apps/DeskMeltServer/WindowCatalog.swift#L49-L125)、[进程实例](https://github.com/Nihondo/DeskMelt/blob/2498f90ee8ca476e099125fccd2b0825845bf18a/Apps/DeskMeltServer/ProcessIdentity.swift#L7-L36)和 [AX 窗口号查询](https://github.com/Nihondo/DeskMelt/blob/2498f90ee8ca476e099125fccd2b0825845bf18a/Apps/DeskMeltServer/AXWindowController.swift#L7-L49)。
- Wisp [v1.0.4 `6b878c1`](https://github.com/pier20-ai/wisp/blob/6b878c147b96116e2f47944a3eb2df86c0c1dc5e/README.md#L118-L122)（[GPL-3.0-or-later](https://github.com/pier20-ai/wisp/blob/6b878c147b96116e2f47944a3eb2df86c0c1dc5e/LICENSE)）的[录屏与辅助功能权限区分](https://github.com/pier20-ai/wisp/blob/6b878c147b96116e2f47944a3eb2df86c0c1dc5e/Sources/wisp/Host/Host.swift#L1602-L1618)、[同框匹配](https://github.com/pier20-ai/wisp/blob/6b878c147b96116e2f47944a3eb2df86c0c1dc5e/Sources/wisp/Host/Injector.swift#L25-L53)和[焦点检查](https://github.com/pier20-ai/wisp/blob/6b878c147b96116e2f47944a3eb2df86c0c1dc5e/Sources/wisp/Host/Injector.swift#L299-L349)。仅参考设计，未复制第三方代码。
