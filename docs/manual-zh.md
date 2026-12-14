# Agent Task Monitor · 桌面任务小组件（DshTaskWidget）

在桌面**右上角**常驻一张置顶小卡片，实时显示 DSH 里每个对话的进度：

```
● 桌面任务执行状态小组件      执行中   1m25s
● 重构登录模块的鉴权流程      执行中     24s
● 排查构建失败              执行完毕   8m29s
```

- 每行一个对话：`状态点 + 对话名 + 状态 + 已耗时`
- 状态：`执行中`（蓝）/`正在停止`（橙）/`执行完毕`（绿）/`失败`（红）
- 执行中的圆点会轻微呼吸闪动，状态变化时颜色平滑过渡，新任务行淡入
- 多任务自动向下排，最多显示 5 行，底部显示 `还有 N 个任务…`（点一下展开/收起）
- 右上角汇总 `N 个执行中`
- 耗时超过 1 小时显示 `3h42m`，超过 1 天显示 `2d5h`
- 跟随 Windows 浅色/深色模式自动切换配色
- 没有任务时自动隐藏，不挡桌面

### 交互

- **拖动卡片**：按住卡片顶部的标题区拖动，松手后记住新位置（写回 `%LOCALAPPDATA%\DshTaskWidget\config.json` 的 `position`）
- **点击底部 `还有 N 个任务…`**：展开全部任务；展开后点击「收起」还原

## 启动

双击项目里的 **`Agent Task Monitor.exe`**，或桌面上的 **Agent Task Monitor** 快捷方式
（静默启动，不会有黑框闪过）。

- exe 内置了 `app\widget.ps1`，启动时自动同步到 `%LOCALAPPDATA%\DshTaskWidget\app\widget.ps1`
  再拉起卡片；**改了 `app\widget.ps1` 之后要双击 `build.cmd` 重新打包 exe**。
- `launch.vbs` 保留为备选启动器（怕 exe 被安全软件拦时用），效果相同。

- 同一时间只会有一个卡片窗口（全局互斥体）。
- 卡片关闭或崩溃后，只要 DSH 还在运行，会自动重新拉起。
- 想让它开机自启：把桌面快捷方式复制一份到 `shell:startup` 文件夹。

## 停止 / 关闭

- 双击项目里的 `stop.cmd`：立即关闭卡片，并放置「暂停标记」，DSH 不会再把卡片拉起来。
- 想恢复：双击桌面快捷方式（会自动删除暂停标记并重新显示）。

## 配置 `config.json`（位置：`%LOCALAPPDATA%\DshTaskWidget\config.json`）

```json
{
  "corner": "top-right",
  "margin": 18,
  "width": 344,
  "maxRows": 5,
  "theme": "auto",
  "position": null
}
```

| 字段 | 说明 |
| --- | --- |
| `corner` | 停靠角：`top-right` / `top-left` / `bottom-right` / `bottom-left` |
| `margin` | 距桌面边缘的像素数 |
| `width` | 卡片宽度（最小 300） |
| `maxRows` | 最多显示几行（默认 5），其余折叠为 `还有 N 个任务…` |
| `theme` | `auto`（跟随 Windows）/ `light` / `dark` |
| `position` | 拖动卡片后自动写入 `{ "left": …, "top": … }`；设为 `null` 恢复按 `corner` 停靠 |

改完保存，双击快捷方式重新启动即可生效。

## 数据来源

卡片本身只负责显示；任务状态由 DSH 的 `dsh-task-widget` 插件写进
`%LOCALAPPDATA%\DshTaskWidget\state.json`（每秒刷新）。卡片在状态文件超过 20 秒
没更新时会自动隐藏，DSH 退出后 15 分钟自动退出。

## 目录

| 路径 | 作用 |
| --- | --- |
| `Agent Task Monitor.exe` | 启动器（内嵌 `app\widget.ps1`，双击即用） |
| `app\widget.ps1` | 卡片本体（PowerShell + WPF） |
| `launcher.cs` | exe 的源码（C# 启动器） |
| `build.cmd` | 改完 `widget.ps1` 后重新打包 exe |
| `make-icon.ps1` | 重新生成黑白配色 `app.ico` |
| `launch.vbs` | 备选静默启动器 |
| `stop.cmd` | 关闭卡片并暂停自动拉起 |
| `app.ico` | 当前图标（白底圆角 + 黑色对勾，九档尺寸） |
| `preview.png` | 卡片效果图 |
| `config.json` | 位置 / 宽度配置（*已迁移到 `%LOCALAPPDATA%\DshTaskWidget\config.json`*） |

## 常见问题

- **卡片没出现**：确认 DSH 正在运行，且 `%LOCALAPPDATA%\DshTaskWidget\state.json` 在持续更新；
  日志在 `%LOCALAPPDATA%\DshTaskWidget\widget.log`。
- **日志里偶尔出现 `another instance is already running`**：这是旧版插件残留的 1 秒定时器在
  重复拉起卡片（被全局互斥体挡下）。重新打开一次 DSH 应用即可彻底清掉。
- **想彻底卸载**：删除本文件夹 + 桌面快捷方式 + `%LOCALAPPDATA%\DshTaskWidget`，
  再在 DSH 的插件管理里禁用 `dsh-task-widget`。
- **中文乱码 / 语法错误**：`app\widget.ps1` 必须保存为 **UTF-8 带 BOM**，
  Windows PowerShell 5.1 会按 ANSI 读取无 BOM 文件。

## 开发 / 自检

不弹窗、渲染一张 PNG 预览（会读取指定状态文件）：

```bat
powershell -STA -ExecutionPolicy Bypass -File app\widget.ps1 -StatePath <state.json> -PreviewPath out.png -SelfTest
```

> 注意：第 2 张图在第 **10 秒** 左右写出（5 秒首帧 + 5 秒刷新验证），
> 对比两张图的耗时文字即可确认计时是否在走。追加 `-Theme light` 或 `-Theme dark`
> 可强制预览配色（默认跟随系统）。

