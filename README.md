# mpv IPTV 套件（选台抽屉 + 本地 HLS/IPTV 加速代理）

一套跨平台（Windows / macOS / Linux）、零第三方 Python 依赖的 [mpv](https://mpv.io/) IPTV 插件组合：

- **`scripts/mpv_iptv_menu`**：多订阅 M3U 频道管理与选台抽屉（支持分组浏览、多关键字与中文输入法实时搜索、收藏/最近观看、`全部`/分源标签页切换、一键复制频道地址、后台同步缓存）。
- **`scripts/mpv_iptv_proxy`**：内置本地 HTTP/HLS 加速代理（支持 `.m3u8` 重写与分片预取、MPEG-TS / udpxy `/rtp/...` 直播流监控、局域网地址直连绕过上游代理、断线自动重连，以及 `F10` OSD 实时面板与 `Alt+o` 网页监控台）。

两个插件既可联合使用，也可单独启用。

---

## 环境要求

- **mpv**（建议较新版本；支持 `osd-overlay` 与 Lua 脚本）
- **Python 3.7+**（仅使用标准库，无需 `pip install` 任何依赖）
  - Windows：`python` / `py -3` 或便携版 Python；macOS / Linux：`python3`
- **curl**（`mpv_iptv_proxy` 的 `F10` OSD 监控与 `mpv_iptv_menu` 拉取远程 M3U 时会调用；Windows 10/11 通常自带 `curl.exe`）

---

## 安装与配置

### 1. 复制插件目录到你的 mpv 配置目录

本仓库根目录结构与 mpv 的便携/用户配置目录一致，直接将 `scripts/` 与 `script-opts/` 合并复制到你的 mpv 配置目录即可：

- **Windows（便携版）**：放在 `mpv.exe` 同级的 `portable_config\`（或将 `scripts\`、`script-opts\` 放到 `mpv.exe` 所在目录，视你的便携版布局而定）
- **Windows（安装版）**：`%APPDATA%\mpv\`
- **macOS / Linux**：`~/.config/mpv/`

### 2. 添加你的 IPTV 订阅源

复制模板文件：

```text
script-opts/iptv_sources.txt.example  ->  script-opts/iptv_sources.txt
```

按以下格式在 `script-opts/iptv_sources.txt` 中填写订阅（每行一条）：

```text
主力源 | https://example.com/playlist.m3u
备用源 | https://example.com/backup.m3u8 | proxy
局域网源 | http://192.168.1.1:4022/playlist.m3u | direct
```

- 第 1 列：订阅显示名称
- 第 2 列：M3U / M3U8 订阅链接（支持 `http://`、`https://`，也支持本地文件路径）
- 第 3 列（可选）：`proxy`（强制走代理）或 `direct`（强制直连）；省略时自动跟随 `mpv_iptv_menu.conf` 中的 `proxy` 设置

> 也可以在 mpv 中打开选台菜单后直接按 **`o`**，自动创建模板并用系统默认编辑器打开 `iptv_sources.txt`。

### 3. （可选）配置代理

- 如需为播流与拉取订阅指定统一上游代理（如本地路由器或本机代理软件），编辑 `script-opts/mpv_iptv_proxy.conf`：
  - `upstream_proxy=http://127.0.0.1:7890`：手动指定上游 HTTP 代理
  - `upstream_proxy=direct`：强制直连
  - 留空或保持注释：按 `HLS_PROXY` 环境变量 -> 系统代理 -> `127.0.0.1:7890` -> 直连 自动探测
- 注意：**不要在 `mpv.conf` 中设置全局 `http-proxy=...`**，以免绕过本地 `mpv_iptv_proxy` 中转代理。
- 局域网地址（`127.0.0.1`、`localhost`、`192.168.x.x`、`10.x.x.x`、`172.16-31.x.x`、`*.local` 等）会自动直连，不经过上游代理。

---

## 快捷键说明

### 全局快捷键（播放中 / 空闲时）

| 按键 | 功能 | 配置项（`mpv_iptv_menu.conf`） |
| --- | --- | --- |
| `F9` / `TAB` | 打开 / 关闭选台菜单 | `hotkey_menu` / `hotkey_menu_alt` |
| `PgUp` / `PgDn` | 切换上一频道 / 下一频道（含小键盘 `KP_PGUP` / `KP_PGDWN`） | `hotkey_prev` / `hotkey_next` |
| `Backspace` | 回到上一个观看的频道 | `hotkey_back` |
| `Alt+f` | 收藏 / 取消收藏当前频道 | `hotkey_fav` |
| `Ctrl+c` / `Alt+c` | 复制当前频道地址到剪贴板（不退出 mpv） | `hotkey_copy` / `hotkey_copy_alt` |
| `Ctrl+r` | 强制刷新全部订阅缓存 | `hotkey_refresh` |
| `F10` | 开启 / 关闭代理请求包 OSD 实时监控 | （`mpv_iptv_proxy` 内置） |
| `Alt+o` | 在浏览器打开代理网页监控面板 | （`mpv_iptv_proxy` 内置） |

### 菜单打开时的键位

- `↑` / `↓` / 滚轮：移动光标；`PgUp` / `PgDn`：整页翻页
- `←` / `→`：在分组栏与频道栏之间切换，或切换顶部标签页
- `TAB` / `Shift+TAB`：向后 / 向前切换订阅标签页（全部 / 收藏 / 最近 / 各订阅源）
- `Enter`（或鼠标左键点击）：播放当前选中频道
- `/` 或 `f`：进入搜索模式（支持键盘与中文输入法实时输入，`Ctrl+v` / macOS `Cmd+v` 粘贴关键词）
- `s`：收藏 / 取消收藏选中频道
- `c` / `Ctrl+c`（macOS `Cmd+c`）：复制选中频道的播放地址
- `r` / `R`：`r` 刷新当前订阅源，`R` 或 `Ctrl+r` 刷新全部订阅
- `o`：打开 `iptv_sources.txt` 编辑订阅列表
- `Backspace`：搜索模式下删除最后一个字符；非搜索模式下返回分组栏
- `Esc`：清空搜索或关闭菜单

---

## 配置文件说明

### `script-opts/mpv_iptv_menu.conf`

- `sources_file`：订阅列表文件路径，默认 `script-opts/iptv_sources.txt`（相对 mpv 配置目录，支持绝对路径或 `~~/`）
- `cache_ttl_mins`：订阅缓存有效期（分钟），默认 `360`
- `proxy`：拉取 M3U 时使用的代理（`auto` / `direct` / `http://host:port`），默认 `auto`
- `auto_open_on_idle`：无文件启动 mpv 时是否自动弹出选台菜单（默认配置文件中为 `no`）
- `resume_last`：空闲启动时是否自动续播上次频道，默认 `no`
- `page_size`：每页显示频道行数，默认 `14`
- `font`：自定义菜单字体，留空则按系统自动选择（Windows `Microsoft YaHei UI` / macOS `PingFang SC` / Linux `Noto Sans CJK SC`）

### `script-opts/mpv_iptv_proxy.conf`

- `upstream_proxy`：上游 HTTP 代理地址，默认留空自动探测
- `prefer_port`：本地优先监听端口，默认 `8899`（设为 `0` 使用随机端口）
- `smooth_motion`：是否注入 `display-resample` 插值配置，默认 `no`（避免高刷 / VRR 显示器开播前几秒出现慢动作）

---

## 注意事项与隐私说明

- `script-opts/iptv_sources.txt` 与 `scripts/mpv_iptv_menu/_cache/`（包含 `catalog.json`、`user_data.json`、`sync_progress.json` 与缓存的 `.m3u` 文件）包含个人订阅地址与观看记录，已写入 `.gitignore`，**切勿上传到公开仓库**。
- `catalog.json` 为本地缓存文件，会在首次启动或按 `Ctrl+r` / `r` 同步时自动按当前设备路径重新生成，无需随仓库分发。

---

## License

[MIT](LICENSE)
