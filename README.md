# Agent Task Monitor

> 一个常驻桌面的极简任务状态卡片：谁在跑、跑到哪一步、跑了多久，一眼看完。
>
> A minimal always-on-top desktop widget that shows running / finished tasks at a glance.

---

## 它是什么

Agent Task Monitor 是 Windows 上的一块小卡片，固定在桌面右上角（可拖动），把「任务」排成一行行列表：

```
● 桌面任务执行状态小…   执行中    3m02s
● 监督的英文           执行完毕   2s
```

- 任务在跑：蓝点 + `执行中` + 实时计时
- 任务结束：绿点 + `执行完毕`，并保留最终耗时
- 多个任务：自动往下排；超过 5 行折叠成 `还有 N 个任务…`，点一下展开

它最初是为 DeepSeek Harness（DSH）的会话任务写的，但**数据源是普通 JSON 文件**，任何程序都能写入，因此也能当通用的后台任务看板用。

## 特性

- **零依赖运行**：单个 exe + 内置 PowerShell 脚本，双击即用，不需要 Python / Node / .NET SDK
- **不打扰**：置顶、无边框、半透明阴影、不抢焦点，不进 Alt+Tab，只在系统托盘常驻一个图标
- **实时**：每 250ms 刷新，计时逐秒走，状态变化有淡入与脉冲动画
- **智能隐藏**：数据源超过 20 秒没更新自动隐藏卡片，DSH 关掉后 15 分钟自动退出
- **深色适配**：跟随 Windows 明暗主题，也可强制 light / dark
- **单实例**：全局互斥体，重复双击不会叠出多张卡片
- **可拖动**：拖到任意位置，松手后记住坐标（写入用户配置）
- **完成即跳转**：任务结束时，如果你不在 DSH 里，桌面窗口会自动弹到前台并切到刚完成的那个会话；卡片上有「完成跳转」开关，可随时关掉

## 环境要求

| 项 | 要求 |
| --- | --- |
| 系统 | Windows 10 / 11（WPF，需要 .NET Framework 4.x；系统自带） |
| 运行时 | PowerShell 5.1（Windows 自带） |
| 构建（可选） | .NET Framework 自带的 `csc.exe`，无需安装 Visual Studio |

## 快速开始

### 方式一：直接用 exe

1. 获取 `Agent Task Monitor.exe`（仓库根目录，或 Releases 附件）
2. 双击运行 —— 卡片出现在桌面右上角
3. 想让它开机自启：见下一节「开机自启」

exe 只是**启动器**：每次运行会把内置的 `app\widget.ps1` 同步到
`%LOCALAPPDATA%\DshTaskWidget\app\widget.ps1`，再以隐藏窗口启动卡片。

## 开机自启

```bat
powershell -ExecutionPolicy Bypass -File autostart.ps1
```

会在当前用户的启动文件夹里放一个快捷方式（不需要管理员，也不写注册表）：

```
%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\Agent Task Monitor.lnk
```

取消自启：

```bat
powershell -ExecutionPolicy Bypass -File autostart.ps1 -Remove
```

说明：

- 登录后启动器会先清掉「已暂停自动拉起」的标记，再隐藏窗口起卡片；
- 卡片是单实例的，DSH 侧自动拉起和开机自启同时触发也只会有一张；
- 没有数据源时卡片 20 秒后自动隐藏、托盘图标保留，DSH 一启动就会重新出现。

### 方式二：从源码构建

```bat
build.cmd
```

产物就是根目录的 `Agent Task Monitor.exe`（约 52 KB）。改完 `app\widget.ps1`
必须重新跑一次 `build.cmd`，exe 才会带上新脚本。

## 数据源协议

卡片读取 `%LOCALAPPDATA%\DshTaskWidget\state.json`，格式如下：

```json
{
  "ts": 1765713600000,
  "rows": [
    {
      "id": "job-1",
      "label": "桌面任务执行状态小组件",
      "status": "running",
      "startedAt": 1765713596000,
      "finishedAt": null
    }
  ]
}
```

| 字段 | 说明 |
| --- | --- |
| `ts` | 本文件写入时间（Unix 毫秒）。超过 20 秒未更新，卡片视为数据源离线并隐藏 |
| `rows[].id` | 任务唯一 ID，用于行复用与动画 |
| `rows[].label` | 显示名，过长会省略号截断 |
| `rows[].status` | `running` / `stopping` / `completed` / `failed`，未知值显示「已取消」 |
| `rows[].startedAt` | 开始时间（Unix 毫秒），用于计时 |
| `rows[].finishedAt` | 结束时间（Unix 毫秒）；`completed` / `failed` 时显示最终耗时 |

**接入任意程序**：只要每秒重写一次这个文件（`ts` 更新为当前时间），卡片就会显示。
例如一个备份脚本：

```powershell
$state = @{ ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); rows = @(
  @{ id = 'backup'; label = '每日备份'; status = 'running'; startedAt = $t0 }
) } | ConvertTo-Json -Depth 4
Set-Content "$env:LOCALAPPDATA\DshTaskWidget\state.json" $state -Encoding UTF8
```

## 配置

配置文件：`%LOCALAPPDATA%\DshTaskWidget\config.json`（首次运行自动创建，拖动卡片后自动写回位置）

```json
{
  "corner": "top-right",
  "margin": 18,
  "width": 376,
  "maxRows": 5,
  "theme": "auto",
  "autoJump": true,
  "position": { "left": 1142.4, "top": 18.4 }
}
```

| 字段 | 说明 |
| --- | --- |
| `corner` | 停靠角：`top-right` / `top-left` / `bottom-right` / `bottom-left` |
| `margin` | 距屏幕边缘的像素数 |
| `width` | 卡片宽度（最小 300，默认 376） |
| `maxRows` | 最多显示几行，其余折叠为 `还有 N 个任务…` |
| `theme` | `auto`（跟随 Windows）/ `light` / `dark` |
| `autoJump` | 任务完成时是否自动跳转（默认 `true`，卡片上的开关直接改它） |
| `position` | 拖动后自动写入；设为 `null` 则恢复按 `corner` 停靠 |

改完保存后重新启动卡片生效。

## 交互

| 操作 | 效果 |
| --- | --- |
| 拖动卡片 | 移动位置，松手后记住坐标 |
| 点击 `还有 N 个任务…` | 展开全部任务；展开后点「收起」还原 |
| 点击右上「● 完成跳转」 | 开关自动跳转（蓝点=开，灰点=关），写回 `config.json` |
| 点击右上「✕」 | 收起卡片：下一个任务出现时自动回来，点托盘图标也能打开 |
| 双击某一行 | 把 DSH 主窗口切到前台并切到该行会话（仅 DSH 模式下有意义） |
| 左键单击托盘图标 | 显示 / 隐藏卡片 |
| 右键托盘图标 | 菜单：`显示 / 隐藏卡片`、`退出小组件` |

托盘图标是关闭卡片的**唯一入口**（卡片本身无边框，不占任务栏，也不出现在 Alt+Tab）。
点「退出小组件」会写一个 `disabled` 标记再结束进程，DSH 侧看到标记后不会再自动拉起；
想重新打开，双击桌面的快捷方式即可（`launch.vbs` 会清掉该标记）。

## 与 DeepSeek Harness 集成

DSH 侧是一个插件 bundle（`dsh-task-widget`），它订阅会话任务状态并每秒写入
`state.json`，同时负责崩溃后重新拉起卡片；卡片关闭后若数据源仍在，也会自动重现。

**完成跳转**分两半配合：

- 客户端（`client.js`）订阅 DSH 的会话状态，某个会话的主任务从「执行中」变为
  「已完成 / 失败」时，记下这个会话并调用 DSH 的工作区服务切过去；
- 卡片（`widget.ps1`）发现 `state.json` 里同一任务从 `running` 变 `completed`，
  负责把 DSH 窗口弹到前台（对隐藏窗口会先 `ShowWindow` 再重试，避免前台锁）。
- 你正停留在 DSH 里时不跳转，避免把正在看的对话切走；多任务同时完成只跳最早完成的那个。

插件目录（仓库内位于 `plugin/dsh-task-widget/`，安装时链接进 DSH profile）：

```
dsh-task-widget/
├── package.json        # 声明 dsh.client / cordis.patch.yml / exports
├── cordis.patch.yml    # 插入插件到 profile
├── host.js             # 宿主侧：聚合会话任务、写 state.json、拉起卡片
├── client.js           # 客户端：监听会话完成 → 切会话
├── widget.ps1          # 卡片脚本副本（与 app\widget.ps1 同步）
└── icon.svg            # 插件图标
```

## 仓库结构

| 路径 | 作用 |
| --- | --- |
| `Agent Task Monitor.exe` | 启动器（内嵌 `app\widget.ps1`） |
| `app\widget.ps1` | 卡片本体（PowerShell + WPF，约 33 KB） |
| `launcher.cs` | exe 的 C# 启动器源码 |
| `build.cmd` | 重新打包 exe |
| `make-icon.ps1` | 生成黑白配色多尺寸 `app.ico` |
| `launch.vbs` | 备选启动器（不依赖 exe，直接起 PowerShell） |
| `autostart.ps1` | 设置 / 取消登录自启（往 Startup 放快捷方式） |
| `stop.cmd` | 关闭卡片并暂停自动拉起 |
| `app.ico` / `icon-256.png` | 应用图标 / 图标预览 |
| `preview.png` | 卡片效果图 |
| `plugin/dsh-task-widget/` | DSH 插件（宿主 + 客户端），完成跳转与自动拉起靠它 |

## 开发与自检

不需要弹窗，直接渲染一张 PNG 预览（6 秒后自动退出）：

```bat
powershell -STA -ExecutionPolicy Bypass -File app\widget.ps1 ^
  -StatePath <state.json> -PreviewPath out.png -SelfTest
```

- 第 1 帧立即写出；第 2 帧（`out.png.2.png`）在约 5 秒后写出，对比两帧的耗时文字即可确认计时在走
- 追加 `-Theme light` 或 `-Theme dark` 可强制配色

> 注意：`app\widget.ps1` 必须保存为 **UTF-8 带 BOM**。Windows PowerShell 5.1 对无 BOM 文件按 ANSI 读取，中文会乱码。

## 疑难排查

| 现象 | 处理 |
| --- | --- |
| 卡片没出现 | 确认 `%LOCALAPPDATA%\DshTaskWidget\state.json` 在持续更新；看日志 `%LOCALAPPDATA%\DshTaskWidget\widget.log` |
| 卡片出现几秒又消失 | 数据源超过 20 秒没写 `ts`，检查写入方是否还在运行 |
| 拖动后位置不对 | 删掉配置里的 `"position": null` 重试；多显示器下以主屏工作区为准 |
| 中文乱码 | `widget.ps1` 不是 UTF-8 BOM，另存为带 BOM 的 UTF-8 |
| 想彻底卸载 | 删除本目录 + `%LOCALAPPDATA%\DshTaskWidget`，并移除开机自启项 |

## 已知限制

- 仅 Windows（WPF 实现）
- 卡片宽度固定、不随内容自适应
- 双击行切换前台依赖 DSH 进程名匹配，其他数据源下不起作用
- **完成跳转**依赖 DSH Web 端处于打开状态（客户端插件跑在页面里）；窗口升降受系统前台锁影响，最长可能延迟约 2 秒

## 更新记录

- **v1.3.0**
  - 新增「完成跳转」：任务结束且你不在 DSH 时，自动弹窗并切到该会话；卡片上可开关
  - 卡片抬到前台改为带重试的实现，隐藏窗口也能拉起
  - 头部重排：标题单独一行、计数缩为副标题，卡片加宽到 376，长任务名不再截断
  - 仓库加入 `plugin/dsh-task-widget/`，插件与卡片一起分发
  - 新增 `autostart.ps1`：一条命令设置 / 取消开机自启（启动文件夹快捷方式）
  - 卡片右上加「✕」：不用时收起，出现新任务自动回来（托盘图标常驻）
- **v1.2.0**
  - 托盘图标与控制菜单（显示/隐藏/退出），不再占任务栏、不进 Alt+Tab
  - 拖动不抖动、计时实时刷新、超过 5 行折叠、双击行激活 DSH
  - 深色主题跟随、位置记忆、单实例互斥、日志去重

## 致谢

- 视觉参考：macOS 通知 / 系统 HUD 的简洁卡片风格
