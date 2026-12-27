# 📦 解压脚本集

> 一组 PowerShell 脚本，专治「伪装成 `.mp4` 的密码保护压缩包」。

这类文件由 SteganographierGUI 之类的工具生成：外层是一段封面视频字节，其后偷偷附加了真正的 ZIP 数据；ZIP 里往往还层层套娃，套着一到多层带密码的压缩包（zip / 7z / rar 及各种分卷）。这些脚本把「去伪装 → 逐层解包 → 落位 → 清理」一条龙全自动化，并按来源预置好对应密码。

所有脚本共用同一套**基于 WinRAR** 的解压引擎，彼此只在「密码、管线层数、最终落位方式」上有差别。

## 环境要求

| 工具 | 期望路径 |
|------|----------|
| WinRAR | `%ProgramFiles%\WinRAR\WinRAR.exe` |
| PowerShell | 7+（`pwsh`）；也兼容 Windows PowerShell 5.1 |

**只用 WinRAR，全程不碰 7-Zip。** 每一层解压都走 WinRAR。这对本仓库处理的压缩包是安全的——它们都不使用 7-Zip-Zstandard 独有的压缩算法（如 zstd）。万一将来某个来源用到了，WinRAR 会解压失败、整条链被判为失败（乖乖保留源文件），而不是被静默误处理。

> ⚠️ 脚本本身保存为 **UTF-8 with BOM**。少了 BOM，PowerShell 5.1 会把中文按 GBK 读取并喜提乱码。

## 快速开始

把 `.mp4` / 压缩包文件丢到脚本所在目录，然后执行：

```powershell
# 默认：工作目录 = 脚本所在目录，整条解压链成功后删除源文件
.\FLYYZ_fixed.ps1

# 保留所有源文件，并指定自定义工作目录
.\FLYYZ_fixed.ps1 -WorkDir "D:\downloads\FLYYZ" -KeepFiles

# SSD 上用 4 路并行解压加速大批量
.\FLYYZ_fixed.ps1 -Parallel 4

# DORO / PADIO 混合批量：先按文件名自动分类，再分别解压
.\DORO_PADIO.ps1

# 统一菜单：方向键交互选择来源，再跑对应管线
.\extract.ps1

# 不知道来源、不知道有几层：自动识别、自动试密码、一直解到底
.\auto.ps1
```

## 脚本一览

| 脚本 | 密码 | 层数 | 管线 | 最终落位 |
|------|------|:----:|------|----------|
| `PADIO.ps1` | `PADIO294` | 2 | mp4 → output0 → output | 智能落位 |
| `FLYYZ_fixed.ps1` | `FLYYZ` | 2 | mp4 → output0 → output | 智能落位 |
| `yecgaa_fixed.ps1` | `yecgaa` | 2 | mp4 → output0 → output | 智能落位 |
| `yejiang.ps1` | `yejiang` | 2 起，循环 | 按内容识别 → 循环解压 → output（含 .jpg 伪装） | 智能落位 |
| `DORO.ps1` | `doro` | 3 | mp4 → output0 → output1 → output | 智能落位 |
| `DORO_PADIO.ps1` | `doro` / `PADIO294` | 3 / 2 起，循环 | 按文件名分类 → 循环解压 → output | 智能落位 |
| `FLYYZ_yecgaa.ps1` | `FLYYZ` / `yecgaa` | 2 起，循环 | 逐个手动分类，改名 F_xx / Y_xx → 循环解压 → output\编号名 | 编号目录 |
| `c291dGhwbHVz.ps1` | `c291dGhwbHVz` | 1 | 直接解压到 output（按相对路径，不改名 mp4） | 结构保留 |
| `custom.ps1` | 自定义（运行时输入，或 `-Password` 传入） | 1 | 直接解压；落位与删除策略用方向键菜单选（参数 `-Mode output/inplace`、`-KeepFiles` 可跳过交互） | 结构保留到 output / 就地平铺，均不套同名文件夹 |
| `yejiang_split_steps_step3_mode.ps1` | `yejiang` | 2 | mp4 → output0 → output（中间层 .jpg 伪装自动还原） | 结构保留 / 扁平化 |
| `extract.ps1` | 见菜单 | 1–3 | 统一菜单分发到各管线 | 视所选管线而定 |
| `auto.ps1` | 自动逐个试（内置 6 个 + 自定义） | 不限（默认上限 10） | 按内容识别 → 循环解压 → output | 智能落位 |

所有脚本都支持 zip / 7z / rar 以及各类分卷（`.z01`、`.001`、`.partN.rar`、`.r00` 等）。

## 参数与配置

除 `yejiang_split_steps_step3_mode.ps1` 外，每个脚本都是参数式的：

- `-WorkDir <路径>`：工作目录，默认是脚本所在目录。
- `-KeepFiles`：保留所有源文件（默认整条链成功后删除源压缩包）。
- `-Password <密码>`：覆盖默认密码（仅单来源脚本支持）。
- `-MaxDepth <N>`：最多解多少层，默认 10（仅循环解压的脚本：`auto.ps1`、`yejiang.ps1`、`DORO_PADIO.ps1`、`FLYYZ_yecgaa.ps1`）。
- `-Parallel <N>`：最多 N 个 WinRAR 同时解压（默认 1 = 串行）；落位与删除始终串行。SSD 建议 2-4，机械硬盘建议保持 1（并行寻道反而更慢）。

`yejiang_split_steps_step3_mode.ps1` 是唯一的例外——运行前请编辑文件顶部的变量：

- `$deleteFlag`（默认 `$true`）：是否在成功后删除源文件。
- `$password`（默认 `"yejiang"`）。
- `$step3Flatten`（默认 `$false`）：`$true` 时把最终内容全部扁平化到 `output\`，否则保留目录结构。
- `$parallel`（默认 `1`）：最多 N 个 WinRAR 同时解压；落位与删除始终串行。

### 统一菜单 `extract.ps1`

把整套引擎包在一个方向键菜单后面，选好来源即套用对应密码并分发到四类管线之一：

- `standard`（层数 2）：PADIO / FLYYZ / yecgaa
- `three-stage`（层数 3）：DORO
- `direct`（层数 1）：c291
- `yejiang`：子菜单——`simple`（深度 2 智能落位）/ `split-structured`（结构保留）/ `split-flatten`（扁平化到 `output\`）；三种模式都会还原中间层的 .jpg 伪装

`doro` 来源还会顺手清理 `好用的VPN和AI茶馆.txt` 之类的垃圾文件。

### 自动循环 `auto.ps1`

不需要知道来源和层数：把文件放进工作目录直接运行，解出来还是压缩包就继续解。

- **按内容识别，不看后缀**：只改了后缀的 zip / 7z / rar、SteganographierGUI 的 mp4 / mp4(zarchiver) / mkv 三种隐写、视频或图片后面拼接的压缩包都能认出来。普通视频和图片不会动。
- **WinRAR 打不开的先切出来**：zarchiver 模式、mkv 附件、视频后面拼接的 7z / rar 等，会先把压缩包部分复制到中间目录再解，这类文件需要额外一份磁盘空间。
- **什么时候停**：某一层基本只有压缩包（占九成以上，或其余文件不到 1MB）才继续往下解；含有程序文件（`.exe`、`.dll` 等）或混有其他内容时视为最终内容，原样放进 `output\`，因此不会拆坏游戏自带的 `data.zip`。`.docx`、`.jar`、`.apk` 等一律不拆。没有继续拆的包会显示 `[KEEP]` 提示。
- **自动试密码**：依次试 `-Password`、脚本同目录 `passwords.txt`（每行一个，UTF-8 编码）和内置的 6 个密码，成功过的优先。仍解不开的，等其他文件都处理完后集中询问一次。
- **失败不丢文件**：整条链全部成功才删除源文件；任何一层失败，源文件都会恢复原名并保留。

专用参数：`-Password <一个或多个>`、`-PasswordFile <路径>`、`-MaxDepth <N>`（默认 10）。中间文件放在 `output0_auto\`；随包附带的说明文件放在 `output\_附带文件\`。

不支持：apate 等会改写文件头的伪装工具，以及改掉了分卷后缀的分卷。这些文件会被跳过或按失败处理，源文件都原样保留。

### 循环解压的固定来源脚本

`yejiang.ps1`、`DORO_PADIO.ps1`、`FLYYZ_yecgaa.ps1` 使用与 `auto.ps1` 相同的识别和循环逻辑，分类方式、密码和落位方式不变。区别在于它们知道来源通常有几层：

- **通常的层数以内**：见到压缩包就解，不管同一层里附带了多大的其他文件。
- **超出之后**：按上面的停止规则决定是否继续。用该来源的密码解不开的包视为内容本身，原样放进 `output\`，不算失败。
- **层数不足**：提前到达最终内容时正常落位，并显示 `[NOTE]` 提示。
- **续跑**：`output0\` 里有上次留下的压缩包、而源文件已经不在时，接着往下解；源文件还在则从源文件重新开始。

## 工作原理

除上述四个循环解压的脚本外，每个脚本都遵循同一套心智模型：

1. **阶段 0 — 去伪装**（`direct` 管线跳过）：把 `.mp4` 改名为 `.zip`，用 WinRAR 解压到隔离的 `output0\<条目名>\`。
2. **阶段 1+ — 逐层解包**：对上一层目录里发现的压缩包再次解压。每个脚本层数固定（1 / 2 / 3）；需要不限层数时用循环解压的脚本。
3. **最终落位**：最后一层把内容放进 `output\`（智能落位或结构保留，按脚本而定）。
4. **链式清理**：只有当某个源的整条链全部成功后，才删除它的压缩包；随后清理空的中间目录。

### 关键设计

- **空解压防护**：WinRAR 的退出码只对「数据加密」的压缩包可靠（密码错 → 7z 退 3、zip 退 10）。但对**头部加密的 7z**（`-mhe=on`），密码错时 WinRAR 会**退出 0 却什么都没解出来**——只看退出码就会误报成功并删除源文件。因此引擎额外要求：一次成功的解压必须在其（全新隔离的）目标目录里产出至少一个文件；「退出 0 但零文件」一律判为失败。这是早期「错密码内层包仍报成功、源文件被删」数据丢失 bug 的根因修复。

- **错误日志校验**：加密的 7z（尤其是「仅存储」方式打包的）在密码错误或文件损坏时，WinRAR 也可能返回 0，并留下空文件夹或部分文件，退出码和空解压防护都会被骗过。因此每次解压都用 `-ilog` 让 WinRAR 把错误写进临时日志，日志里只要有记录就按失败处理，源文件保留。zip 例外：它的退出码是可靠的，而隐写工具会在文件尾部写入假的 RAR 签名，使 WinRAR 正常解压的同时也记下错误，所以 zip 只看退出码。

- **链式清理（chain-scoped cleanup）**：绝不在单步解压成功后就急着删源文件。每个初始源都带一条清理链，记录其改名后的源压缩包与由它衍生的全部中间/最终压缩包，只有整条链所需的各阶段都成功才删除；失败的链会保留源文件和中间压缩包以便排查。在层数 3 的管线里，中间层失败会直接跳过最终层。

- **智能落位**（`Move-SmartExtractedContent`）：WinRAR 无法把压缩包内容列到标准输出，于是先把它解压进 `output\` 下的隔离临时目录再检查结构——若顶层至少含一个文件夹，就把每个顶层条目直接移入 `output\`；若顶层全是散落文件，则把临时目录改名为同名子目录，避免文件散落一地。

- **并行解压**（`Invoke-ExtractionBatch`）：`-Parallel N` 时最多 N 个 WinRAR 进程同时解压，结果严格按提交顺序收割；并行的只有解压本身，目录预分配、落位、删除等所有「检查再动作」步骤始终留在主线程串行执行，并行度 1 时与逐个串行完全等价。

- **估算进度条**（`Show-ExtractionProgress`）：WinRAR.exe 是 GUI 程序，不会向控制台输出任何进度。引擎在等待解压进程退出期间每 300ms 用 `Write-Progress` 刷新进度条（并行时每路一条）——百分比按「已解出字节 ÷ 源压缩包字节（分卷计全组）」估算、上限钳 99%，并附上最近解出的文件名。在 PowerShell 7 中，进度渲染会临时把 `MaxWidth` 减去 CJK 宽度赤字（避免默认 `Minimal` 单行视图把全角宽度算错、把右 `]` 挤到下一行），并对标签/状态按终端列宽 + CJK 全角宽度自适应截断（优先裁文件名、加省略号）。Windows PowerShell 5.1 没有 `$PSStyle`、只有占用底部保留区的经典进度条，与 CJK 日志叠加会错位重绘且无法压窄，故 5.1 下直接不渲染进度（每个包仍有 `[EXTRACT]` 日志）。内容多为已压缩媒体（接近 store 存储），估算接近真实；进度仅供观察，成败判定仍以退出码 + 空解压防护为准。

- **跨链分卷重组**（`Merge-SplitVolumeGroups`，除 direct 管线的 `c291dGhwbHVz.ps1` 与 `custom.ps1`（无隔离目录、天然免疫）外全部脚本内置）：有的批次把内层先切成分卷（zip/7z/rar 各式），再把**每一卷**单独伪装成一个 mp4。阶段 0 的隔离目录会把同组分卷拆散到多个 `output0\` 子目录，下一层从入口卷解压会因找不到后续卷而失败。引擎在下一层扫描前把分散的同组卷聚回入口卷所在目录，并把相关链合并——整组解压成功才删全部外层源，失败则全部保留；入口卷缺失、卷名重复或目录混装其他文件时保守放弃重组并警告。

- **yejiang 的 .jpg 伪装**（`Convert-JpgToZip`，用于 `yejiang_split_steps_step3_mode.ps1` 和 `extract.ps1` 的 yejiang 三种模式；`yejiang.ps1` 由循环引擎按内容识别，不需要这一步）：yejiang 的中间压缩包还可能再伪装成 `.jpg`。第二次解压扫描入口之前，先在中间目录里递归查找 `.jpg`，把文件末尾带 zip 结构（EOCD 签名 `PK\x05\x06`）的改名为 `.zip`，然后照常解压、随链清理。zip 直接改扩展名、图片后面追加 zip 的「图种」都能识别。真正的图片保持原名不动，否则改成 `.zip` 后必然解压失败，拖垮整条链。simple 模式在断点续传扫描之前做这一步，所以旧运行留下的、只剩 `.jpg` 的 `output0` 目录也能续跑。

- **断点续传**：若上次运行已完成阶段 0、之后才失败，重跑时会扫描仍含压缩包的 `output0\<条目名>\` 目录并作为阶段 0 任务续跑，免去手动恢复已删除源 `.zip` 的麻烦。

- **长路径兼容**（`Enable-LongPathMode`，全部脚本内置）：在没有启用系统长路径（`LongPathsEnabled`）的电脑上，Windows PowerShell 5.1 能列出完整路径达到 260 字符的文件，却无法访问它，表现为重命名报「不存在项」、源包删不掉。脚本启动时会自动探测，必要时把工作目录换成 `\\?\` 前缀形式来绕过限制，文件名不会被截断，也不需要改系统设置。PowerShell 7 和已启用长路径的系统不受影响，行为不变。

- **路径安全 & 不覆盖**：全程使用 `-LiteralPath`，正确处理含 `[` `]`、中文、空格等字符的文件名；目标目录冲突时加 `__2`/`__3` 后缀，落位冲突时把既有项改名为 `__existing_2` 等再移入；WinRAR 以 `-or` 调用作为第二道保险。

## 密码说明

各脚本按来源在顶部硬编码了密码：`yejiang`、`doro`、`PADIO294`、`c291dGhwbHVz`、`yecgaa`、`FLYYZ`。这些是用于解开第三方资源的固定口令，明文存放属设计取舍。⚠️ 本仓库为公开仓库，上述密码随源码一并公开。例外：`custom.ps1` 不内置密码，用 `-Password` 传入，不传则运行时询问；`auto.ps1` 会逐个尝试上述密码，自己的密码写进 `passwords.txt` 即可（已被 git 忽略，不会上传）。

新增来源时，复制 `FLYYZ_fixed.ps1`（标准的深度 2 模板：WinRAR-only、智能落位、空解压防护、链式删除），只改 `$Password` 和头部显示名即可。

---

<details>
<summary><b>English version (click to expand)</b></summary>

<br>

# 📦 Archive Extraction Scripts

> A set of PowerShell scripts that tackle **password-protected archives disguised as `.mp4` files**.

These files are produced by tools like SteganographierGUI: a cover-video byte stream up front, with the real ZIP data quietly appended behind it — and the ZIP usually nests one or more password-protected archives inside (zip / 7z / rar and all kinds of split volumes). These scripts automate the whole **unmask → unwrap → place → clean up** pipeline, with the right password preset per source.

Every script shares one **WinRAR-based** extraction engine; they differ only in password, pipeline depth, and final-placement behaviour.

## Requirements

| Tool | Expected path |
|------|---------------|
| WinRAR | `%ProgramFiles%\WinRAR\WinRAR.exe` |
| PowerShell | 7+ (`pwsh`); also works under Windows PowerShell 5.1 |

**WinRAR only — never 7-Zip.** Every stage extracts with WinRAR. This is safe for the archives in this repo: none of them use 7-Zip-Zstandard-only compression methods (e.g. zstd). If a future source ever does, WinRAR will fail and the whole chain is reported as failed (source files kept), rather than being silently mishandled.

> ⚠️ The scripts themselves are saved as **UTF-8 with BOM**. Without the BOM, PowerShell 5.1 reads the CJK text as GBK and corrupts it.

## Quick Start

Drop the `.mp4` / archive files into the script's directory, then run:

```powershell
# Default: WorkDir = script location, deletes source files after a chain fully succeeds
.\FLYYZ_fixed.ps1

# Keep all source files, specify a custom work directory
.\FLYYZ_fixed.ps1 -WorkDir "D:\downloads\FLYYZ" -KeepFiles

# Speed up large batches with 4 concurrent extractions (SSD)
.\FLYYZ_fixed.ps1 -Parallel 4

# Mixed DORO/PADIO batch: auto-classifies by file name before extracting
.\DORO_PADIO.ps1

# Unified menu: pick the source interactively, then run the matching pipeline
.\extract.ps1

# Unknown source or depth: detect, try passwords, and keep extracting to the end
.\auto.ps1
```

## Scripts at a Glance

| Script | Password | Depth | Pipeline | Final placement |
|------|------|:----:|------|----------|
| `PADIO.ps1` | `PADIO294` | 2 | mp4 → output0 → output | smart |
| `FLYYZ_fixed.ps1` | `FLYYZ` | 2 | mp4 → output0 → output | smart |
| `yecgaa_fixed.ps1` | `yecgaa` | 2 | mp4 → output0 → output | smart |
| `yejiang.ps1` | `yejiang` | 2+, loop | detect by content → extract in a loop → output (incl. .jpg disguise) | smart |
| `DORO.ps1` | `doro` | 3 | mp4 → output0 → output1 → output | smart |
| `DORO_PADIO.ps1` | `doro` / `PADIO294` | 3+ / 2+, loop | classified by file name → extract in a loop → output | smart |
| `FLYYZ_yecgaa.ps1` | `FLYYZ` / `yecgaa` | 2+, loop | per-file manual classify, renamed F_xx / Y_xx → extract in a loop → output\number | numbered dir |
| `c291dGhwbHVz.ps1` | `c291dGhwbHVz` | 1 | direct to output (by relative path, no mp4 rename) | structure-preserving |
| `custom.ps1` | custom (typed at run time, or `-Password`) | 1 | direct; placement + deletion chosen via arrow-key menus (bypass with `-Mode output/inplace`, `-KeepFiles`) | structure-preserving / in-place flatten, never a same-name folder |
| `yejiang_split_steps_step3_mode.ps1` | `yejiang` | 2 | mp4 → output0 → output (inner .jpg disguise auto-restored) | structure-preserving / flatten |
| `extract.ps1` | see menu | 1–3 | unified menu dispatching to each pipeline | depends on chosen pipeline |
| `auto.ps1` | tried automatically (6 built-in + your own) | unlimited (capped at 10 by default) | detect by content → extract in a loop → output | smart |

Every script supports zip / 7z / rar and all kinds of split sets (`.z01`, `.001`, `.partN.rar`, `.r00`, etc.).

## Parameters & Config

Except for `yejiang_split_steps_step3_mode.ps1`, every script is parameter-based:

- `-WorkDir <path>`: work directory, defaults to the script's location.
- `-KeepFiles`: keep all source files (by default source archives are deleted after a chain fully succeeds).
- `-Password <pw>`: override the default password (single-source scripts only).
- `-MaxDepth <N>`: maximum number of layers, default 10 (looping scripts only: `auto.ps1`, `yejiang.ps1`, `DORO_PADIO.ps1`, `FLYYZ_yecgaa.ps1`).
- `-Parallel <N>`: up to N concurrent WinRAR extractions (default 1 = serial); placement and deletion always stay serial. 2-4 recommended on SSDs; keep 1 on HDDs (parallel seeking is slower).

`yejiang_split_steps_step3_mode.ps1` is the one exception — edit the variables at the top of the file before running:

- `$deleteFlag` (default `$true`): whether to delete source files on success.
- `$password` (default `"yejiang"`).
- `$step3Flatten` (default `$false`): when `$true`, flatten all final content into `output\`; otherwise keep the directory structure.
- `$parallel` (default `1`): up to N concurrent WinRAR extractions; placement and deletion always stay serial.

### Unified menu `extract.ps1`

Wraps the whole engine behind an arrow-key menu; pick a source and it applies the matching password and dispatches to one of four pipelines:

- `standard` (depth 2): PADIO / FLYYZ / yecgaa
- `three-stage` (depth 3): DORO
- `direct` (depth 1): c291
- `yejiang`: a sub-menu — `simple` (depth-2 smart) / `split-structured` (structure-preserving) / `split-flatten` (flatten into `output\`); all three restore the inner .jpg disguise

The `doro` source also cleans up junk files like `好用的VPN和AI茶馆.txt`.

### Automatic loop `auto.ps1`

No need to know the source or the depth: put the files in the work directory and run it. As long as a layer yields more archives, it keeps extracting.

- **Detects by content, not extension**: zip / 7z / rar with a changed extension, SteganographierGUI's mp4 / mp4(zarchiver) / mkv modes, and archives appended to a video or image. Ordinary videos and images are left alone.
- **Carves out what WinRAR cannot open**: for zarchiver mode, mkv attachments, or a 7z / rar appended to a video, the archive part is first copied into the work folder. These files need extra disk space for that copy.
- **When it stops**: it only goes deeper when a layer is essentially all archives (90% or more by size, or under 1 MB of other files). A layer with program files (`.exe`, `.dll`, etc.) or other content is treated as final and placed in `output\` as is, so a game's own `data.zip` is never taken apart. `.docx`, `.jar`, `.apk` and the like are never unpacked. Archives left inside are reported with a `[KEEP]` line.
- **Tries passwords automatically**: `-Password`, then `passwords.txt` next to the script (one per line, UTF-8), then the 6 built-in ones, with recently successful ones first. Whatever is still locked is asked about once, after everything else is done.
- **Failures never lose files**: the source is deleted only when the entire chain succeeds; if any layer fails, the source gets its original name back and is kept.

Its own parameters: `-Password <one or more>`, `-PasswordFile <path>`, `-MaxDepth <N>` (default 10). Intermediate files go to `output0_auto\`; readme-type files that came along go to `output\_附带文件\`.

Not supported: tools such as apate that rewrite the file header, and split volumes whose volume suffix was changed. These are skipped or reported as failed; the files stay as they were.

### Looping scripts with a fixed source

`yejiang.ps1`, `DORO_PADIO.ps1` and `FLYYZ_yecgaa.ps1` use the same detection and loop as `auto.ps1`; their classification, passwords and placement are unchanged. The difference is that they know how many layers the source usually has:

- **Within the usual depth**: every archive is extracted, no matter how large the other files in the same layer are.
- **Beyond it**: the stop rule above decides whether to go deeper. An archive the source's password cannot open is content in its own right; it is placed in `output\` as is and does not count as a failure.
- **Fewer layers than usual**: the content is placed normally, with a `[NOTE]` line.
- **Resume**: if `output0\` still holds archives from an earlier run and the source file is gone, extraction continues from there; if the source is still present, it starts over from the source.

## How It Works

Except for the four looping scripts above, every script follows the same mental model:

1. **Stage 0 — Unmask** (skipped by the `direct` pipeline): rename `.mp4` → `.zip`, extract with WinRAR into an isolated `output0\<entry-name>\`.
2. **Stage 1+ — Unwrap**: re-extract the archives found in the previous stage's directory. Each script has a fixed depth (1 / 2 / 3); use a looping script when the depth varies.
3. **Final placement**: the last layer places content into `output\` (smart or structure-preserving, per script).
4. **Chain-scoped cleanup**: a source's archives are deleted only after its whole chain succeeds; then empty intermediate dirs are removed.

### Key Design

- **Empty-extraction guard**: WinRAR's exit code is only reliable for *data*-encrypted archives (wrong password → 7z exits 3, zip exits 10). But for a **header-encrypted 7z** (`-mhe=on`), a wrong password makes WinRAR **exit 0 while extracting nothing** — trusting the exit code alone reports false success and deletes the source. So the engine also requires that a successful extraction produced at least one item in its (freshly isolated) target dir; "exit 0 but zero items" is treated as failure. This is the root-cause fix for the earlier data-loss bug.

- **Error-log check**: for encrypted 7z archives (especially store-mode ones), WinRAR may exit 0 even when the password is wrong or the file is corrupted, leaving empty folders or only some of the files behind — which fools both the exit code and the empty-extraction guard. So every extraction also uses `-ilog` to have WinRAR write errors to a temporary log; any logged error counts as a failure and the source is kept. Zip is the exception: its exit code is reliable, while steganography tools write fake RAR signatures at the end of the file, which make WinRAR log errors even though it extracts the zip correctly. So zip is judged by exit code alone.

- **Chain-scoped cleanup**: never delete source archives right after one step succeeds. Each initial source carries a cleanup chain tracking its renamed source archive plus every intermediate/final archive derived from it; it is deleted only after all required stages succeed. Failed chains keep their source and intermediate archives for debugging. In the depth-3 pipeline, a failed middle layer skips the final layer entirely.

- **Smart placement** (`Move-SmartExtractedContent`): WinRAR can't list an archive's contents to stdout, so it extracts into an isolated temp dir under `output\` first and inspects the structure — if the top level has at least one folder, each top-level item is moved into `output\`; if it's all loose files, the temp dir is renamed to a same-name subdirectory to avoid scattering files.

- **Parallel extraction** (`Invoke-ExtractionBatch`): with `-Parallel N`, up to N WinRAR processes extract concurrently and results are harvested strictly in submission order; only the extraction itself runs in parallel — directory preallocation, placement, and deletion (every check-then-act step) always stay serial on the main thread, and parallelism 1 is exactly equivalent to the serial path.

- **Estimated progress bars** (`Show-ExtractionProgress`): WinRAR.exe is a GUI-subsystem program and never writes progress to the console. While waiting for an extraction process, the engine refreshes a `Write-Progress` bar every 300ms (one per in-flight task) — the percentage is estimated as extracted bytes ÷ source archive bytes (split sets counted whole), capped at 99%, plus the most recently extracted file name. In PowerShell 7, progress rendering temporarily reduces `MaxWidth` by the CJK width deficit (avoiding the default `Minimal` single-line view mismeasuring full-width characters and wrapping the closing `]` onto a second line), while activity and status are clamped to the terminal width with CJK-aware display widths (full-width chars = 2 columns, file name truncated first with an ellipsis). Windows PowerShell 5.1 has no `$PSStyle` and only the classic reserved-region bar, which mis-renders against CJK logs and can't be narrowed, so 5.1 skips progress rendering entirely (the per-archive `[EXTRACT]` line still shows what is extracting). Content is mostly already-compressed media (near-store), so the estimate stays close to reality; progress is display-only — success is still judged solely by exit code + the empty-extraction guard.

- **Cross-chain volume regrouping** (`Merge-SplitVolumeGroups`, built into every script except the direct pipelines `c291dGhwbHVz.ps1` and `custom.ps1`, which have no isolation dirs and are immune): some batches split the inner archive into a multi-volume set (zip/7z/rar) and disguise **each volume** as its own mp4. Stage-0 isolation then scatters the set across multiple `output0\` subdirs and the next layer fails from the entry volume (WinRAR cannot search volumes across directories). Before the next layer's scan, the engine moves scattered volumes of the same group back into the entry volume's directory and merges the involved chains — the whole set of outer sources is deleted only when the regrouped extraction succeeds, and all preserved on failure; missing entry volume, duplicate volume names, or mixed-content dirs make it conservatively skip the group with a warning.

- **yejiang .jpg disguise** (`Convert-JpgToZip`, used by `yejiang_split_steps_step3_mode.ps1` and all three yejiang modes of `extract.ps1`; `yejiang.ps1` detects by content in the loop engine and does not need this step): yejiang's intermediate archives may additionally be disguised as `.jpg`. Before the second extraction scans for entrypoints, the intermediate dirs are searched recursively for `.jpg` files, and those whose tail carries a zip structure (EOCD signature `PK\x05\x06`) are renamed to `.zip`, then extracted and chain-cleaned as usual. Both a zip with a changed extension and an image with a zip appended to it are detected. Real images keep their name; renaming one to `.zip` would fail extraction and sink the whole chain. The simple mode runs this before the resume scan, so an `output0` dir left by an earlier run that holds only a `.jpg` is resumed too.

- **Resume**: if a prior run finished stage 0 and only failed later, a rerun scans `output0\<entry-name>\` dirs that still contain archives and resumes them as stage-0 jobs — no need to manually restore already-deleted source `.zip` files.

- **Long path support** (`Enable-LongPathMode`, built into every script): on machines without system long paths enabled (`LongPathsEnabled`), Windows PowerShell 5.1 can list a file whose full path reaches 260 characters but cannot access it — renaming reports that the item does not exist, and source archives are silently left undeleted. The scripts detect this at startup and, when needed, switch the work directory to its `\\?\` form to bypass the limit. File names are never truncated and no system setting has to change. PowerShell 7 and systems with long paths enabled are unaffected.

- **Path safety & no overwrite**: `-LiteralPath` everywhere to handle names with `[` `]`, CJK, spaces, etc.; target-dir conflicts get a `__2`/`__3` suffix, placement conflicts rename the existing item to `__existing_2` etc. before moving the new one in; WinRAR is invoked with `-or` as a second guard.

## Passwords

Passwords are hardcoded per source at the top of each script: `yejiang`, `doro`, `PADIO294`, `c291dGhwbHVz`, `yecgaa`, `FLYYZ`. These are fixed credentials for unlocking third-party resources; plaintext storage is a deliberate trade-off. ⚠️ This is a public repository, so the passwords above are published along with the source. Exception: `custom.ps1` has no built-in password — pass `-Password`, or it prompts at run time. `auto.ps1` tries all of the above; put your own in `passwords.txt` (git-ignored, never uploaded).

To add a new source, copy `FLYYZ_fixed.ps1` (the canonical depth-2 template: WinRAR-only, smart placement, empty-guard, chain-scoped deletion) and change only `$Password` and the display name in the header.

</details>
