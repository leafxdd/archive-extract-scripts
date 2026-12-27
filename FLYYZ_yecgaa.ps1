#Requires -Version 5.1
<#
.SYNOPSIS
    FLYYZ/yecgaa 手动分类融合解压脚本（全 WinRAR 版）
.DESCRIPTION
    1. 按文件内容找出工作目录里的压缩包（伪装成 .mp4 / 图片的、只改了后缀的、普通压缩包和分卷），
       对每个非 F_*/Y_* 编号名的来源弹出方向键菜单手动选择：FLYYZ（密码 FLYYZ）/ yecgaa（密码 yecgaa）/ 跳过。
       全部询问完毕后才开始处理（需先知道每组总数，才能确定编号补零宽度）。
    2. 改名为编号名：F_1.zip、F_2.7z…（yecgaa 组为 Y_1.zip…）；分卷整组改名（F_4.zip+F_4.z01…）。
       组内数量达两位数时补零（F_01），三位数 F_001，以此类推。
    3. 逐层解压到 output0\<来源>\<编号名>\<序号>\（隔离，不平铺）。
    4. 每解一层就重新检查，不限定层数：固有层数以内见到压缩包就解；超过之后，这一层基本都是压缩包才继续，
       否则视为最终内容（含程序文件的一层不会再拆）。固有层数之外解不开的压缩包原样放进 output
    5. 最终内容全部放进 output\<编号名>\（输出不分来源，不做 smart 判断）。固有层数之外的某一层有多个
       压缩包时，各放一个子文件夹，避免互相混在一起。
    6. 只有整条解压链全部成功后才删除源文件；失败时源文件保留编号名，重跑时按前缀直接识别，不再询问。
.NOTES
    全部解压均使用 WinRAR，不依赖 7-Zip。
    压缩包按文件内容识别，不看后缀；普通视频和图片不会被改名或解压。
    中间文件放在 output0\；某个中间压缩包解开后立即删除以节省空间（源文件仍在，可随时重来）。
    -MaxDepth N 限制最多解多少层（默认 10）。
    -Parallel N 可让最多 N 个 WinRAR 同时解压（默认 1 = 串行）；落位与删除始终串行。
    SSD 建议 2-4，机械硬盘建议保持 1（并行寻道反而更慢）。
#>

param(
    [string]$WorkDir = $PSScriptRoot,
    [switch]$KeepFiles = $false,
    [int]$MaxDepth = 10,
    [int]$Parallel = 1
)

# ==================== 初始化 ====================
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$PSDefaultParameterValues['*:Encoding'] = 'utf8'

$WinRarExe = Join-Path $env:ProgramFiles "WinRAR\WinRAR.exe"
$DeleteFlag = -not $KeepFiles

# ==================== 长路径兼容 ====================
# 长路径兼容：Windows PowerShell 5.1 在未启用系统长路径（LongPathsEnabled=0）的电脑上，达到 260 字符的
# 路径能被枚举出来，却无法按完整路径访问：Rename-Item 报"不存在项"，Test-Path 返回 False，删除静默失效。
# 此时把工作目录换成 \\?\ 前缀形式，由它派生的所有路径随之绕过限制，文件名无需截断。
# PowerShell 7 与已启用长路径的系统不进入兼容模式，行为不变。
function Test-LongPathSupport {
    if ($PSVersionTable.PSVersion.Major -ge 6) { return $true }
    # 只读探测：查询一个超长且必不存在的文件。支持长路径时系统答"文件不存在"，不支持时答"路径无效"。
    # 直接测当前进程的实际能力，比读注册表可靠（还受宿主程序清单、改完是否重启进程影响）。
    try {
        [void][System.IO.File]::GetAttributes((Join-Path $env:SystemRoot ('x' * 250)))
        return $true
    } catch [System.IO.FileNotFoundException] {
        return $true
    } catch {
        return $false
    }
}

function ConvertTo-LongPath {
    param([Parameter(Mandatory)][string]$Path)
    # \\?\ 路径不再做规范化，必须先展开成绝对路径
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if ($full.StartsWith('\\?\', [System.StringComparison]::Ordinal)) { return $full }
    $full = [System.IO.Path]::GetFullPath($full)
    if ($full.StartsWith('\\', [System.StringComparison]::Ordinal)) { return '\\?\UNC\' + $full.Substring(2) }
    return '\\?\' + $full
}

# 去掉 \\?\ 前缀，供界面显示和传给 WinRAR（WinRAR 自身支持长路径）。
function ConvertTo-PlainPath {
    param([Parameter(Mandatory)][string]$Path)
    if ($Path.StartsWith('\\?\UNC\', [System.StringComparison]::OrdinalIgnoreCase)) { return '\\' + $Path.Substring(8) }
    if ($Path.StartsWith('\\?\', [System.StringComparison]::Ordinal)) { return $Path.Substring(4) }
    return $Path
}

# 5.1 的 Join-Path / Rename-Item 不认 \\?\ 路径（把 ? 当驱动器解析而报错），兼容模式下以别名换成这两个实现。
function Join-LongPath {
    param(
        [Parameter(Mandatory, Position = 0)][string]$Path,
        [Parameter(Mandatory, Position = 1)][AllowEmptyString()][string]$ChildPath
    )
    return $Path.TrimEnd('\') + '\' + $ChildPath.TrimStart('\')
}

function Rename-LongPathItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LiteralPath,
        [Parameter(Mandatory)][string]$NewName
    )
    $target = Join-LongPath (Split-Path -Parent $LiteralPath) $NewName
    try {
        if ([System.IO.Directory]::Exists($LiteralPath)) { [System.IO.Directory]::Move($LiteralPath, $target) }
        else { [System.IO.File]::Move($LiteralPath, $target) }
    } catch {
        throw $_.Exception.GetBaseException().Message
    }
}

# 需要时启用兼容模式，返回后续应使用的工作目录；不需要（或 .NET 过旧、不认 \\?\）时原样返回。
function Enable-LongPathMode {
    param([Parameter(Mandatory)][string]$RootDir)

    if (Test-LongPathSupport) { return $RootDir }
    try { $longRoot = ConvertTo-LongPath -Path $RootDir } catch { return $RootDir }
    if (-not [System.IO.Directory]::Exists($longRoot)) { return $RootDir }

    Set-Alias -Name Join-Path -Value Join-LongPath -Scope Script
    Set-Alias -Name Rename-Item -Value Rename-LongPathItem -Scope Script
    Write-Host "[INFO] 系统未启用长路径支持，已切换到长路径兼容模式" -ForegroundColor DarkGray
    return $longRoot
}

$WorkDir = Enable-LongPathMode -RootDir $WorkDir

$Output0 = Join-Path $WorkDir "output0"
$Output  = Join-Path $WorkDir "output"

$Profiles = @{
    FLYYZ = [pscustomobject]@{
        Key      = "FLYYZ"
        Display  = "FLYYZ"
        Password = "FLYYZ"
        Prefix   = "F"
        Depth    = 2
    }
    yecgaa = [pscustomobject]@{
        Key      = "yecgaa"
        Display  = "yecgaa"
        Password = "yecgaa"
        Prefix   = "Y"
        Depth    = 2
    }
}

# ==================== 基础工具函数 ====================
function Show-Menu {
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string[]]$Options
    )

    $selected = 0
    $cursorVisible = [Console]::CursorVisible
    [Console]::CursorVisible = $false

    $topLeft = [char]0x2554
    $topRight = [char]0x2557
    $bottomLeft = [char]0x255A
    $bottomRight = [char]0x255D
    $horizontal = [char]0x2550
    $vertical = [char]0x2551
    $middleLeft = [char]0x2560
    $middleRight = [char]0x2563

    function Get-DisplayWidth {
        param([string]$Text)

        $width = 0
        foreach ($char in $Text.ToCharArray()) {
            $code = [int]$char
            if (($code -ge 0x1100 -and $code -le 0x115F) -or
                ($code -ge 0x2E80 -and $code -le 0xA4CF -and $code -ne 0x303F) -or
                ($code -ge 0xAC00 -and $code -le 0xD7A3) -or
                ($code -ge 0xF900 -and $code -le 0xFAFF) -or
                ($code -ge 0xFE10 -and $code -le 0xFE6F) -or
                ($code -ge 0xFF01 -and $code -le 0xFF60) -or
                ($code -ge 0xFFE0 -and $code -le 0xFFE6)) {
                $width += 2
            } else {
                $width += 1
            }
        }
        return $width
    }

    function Get-ConsoleWindowWidth {
        try {
            $width = $Host.UI.RawUI.WindowSize.Width
            if ($width -gt 0) { return $width }
        } catch { }

        try {
            $width = [Console]::WindowWidth
            if ($width -gt 0) { return $width }
        } catch { }

        return 80
    }

    function Limit-ToDisplayWidth {
        param(
            [string]$Text,
            [int]$MaxWidth
        )

        if ($MaxWidth -le 0) { return "" }
        if ((Get-DisplayWidth -Text $Text) -le $MaxWidth) { return $Text }

        $suffix = "..."
        $suffixWidth = Get-DisplayWidth -Text $suffix
        if ($MaxWidth -le $suffixWidth) { return "." * $MaxWidth }

        $targetWidth = $MaxWidth - $suffixWidth
        $usedWidth = 0
        $builder = [System.Text.StringBuilder]::new()
        foreach ($char in $Text.ToCharArray()) {
            $charWidth = Get-DisplayWidth -Text ([string]$char)
            if (($usedWidth + $charWidth) -gt $targetWidth) { break }
            [void]$builder.Append($char)
            $usedWidth += $charWidth
        }

        return $builder.ToString() + $suffix
    }

    function Pad-ToDisplayWidth {
        param([string]$Text, [int]$TargetWidth)

        $displayWidth = Get-DisplayWidth -Text $Text
        $pad = $TargetWidth - $displayWidth
        if ($pad -gt 0) { return $Text + (' ' * $pad) }
        return $Text
    }

    function Test-ConsoleKeyAvailable {
        try {
            return [Console]::KeyAvailable
        } catch {
            return $false
        }
    }

    $allLines = @(" $Title ") + ($Options | ForEach-Object { "  > $_" })
    $maxWidth = ($allLines | ForEach-Object { Get-DisplayWidth -Text $_ } | Measure-Object -Maximum).Maximum

    try {
        while ($true) {
            $windowWidth = Get-ConsoleWindowWidth
            $maxInnerWidth = [Math]::Max(1, $windowWidth - 3)
            $desiredWidth = [Math]::Max($maxWidth + 2, 30)
            $width = [Math]::Min($desiredWidth, $maxInnerWidth)

            [Console]::Clear()
            $border = "$horizontal" * $width
            Write-Host "$topLeft$border$topRight" -ForegroundColor Cyan
            $titleText = Pad-ToDisplayWidth -Text (Limit-ToDisplayWidth -Text " $Title " -MaxWidth $width) -TargetWidth $width
            Write-Host "$vertical$titleText$vertical" -ForegroundColor Cyan
            Write-Host "$middleLeft$border$middleRight" -ForegroundColor Cyan

            for ($i = 0; $i -lt $Options.Count; $i++) {
                $marker = if ($i -eq $selected) { '>' } else { ' ' }
                $optionText = Limit-ToDisplayWidth -Text "  $marker $($Options[$i])" -MaxWidth $width
                $text = Pad-ToDisplayWidth -Text $optionText -TargetWidth $width
                Write-Host "$vertical" -NoNewline -ForegroundColor Cyan
                if ($i -eq $selected) {
                    Write-Host $text -NoNewline -ForegroundColor Green
                } else {
                    Write-Host $text -NoNewline -ForegroundColor White
                }
                Write-Host "$vertical" -ForegroundColor Cyan
            }

            Write-Host "$bottomLeft$border$bottomRight" -ForegroundColor Cyan
            Write-Host ""
            $helpText = Limit-ToDisplayWidth -Text "  Up/Down 选择，Enter 确认，Esc 跳过" -MaxWidth ([Math]::Max(1, $windowWidth - 1))
            Write-Host $helpText -ForegroundColor DarkGray

            $redraw = $false
            while (-not $redraw) {
                if ((Get-ConsoleWindowWidth) -ne $windowWidth) {
                    $redraw = $true
                    break
                }

                if (Test-ConsoleKeyAvailable) {
                    $key = [Console]::ReadKey($true)
                    switch ($key.Key) {
                        'UpArrow' {
                            $selected = if ($selected -gt 0) { $selected - 1 } else { $Options.Count - 1 }
                            $redraw = $true
                        }
                        'DownArrow' {
                            $selected = if ($selected -lt $Options.Count - 1) { $selected + 1 } else { 0 }
                            $redraw = $true
                        }
                        'Enter'  { return $selected }
                        'Escape' { return -1 }
                    }
                } else {
                    Start-Sleep -Milliseconds 80
                }
            }
        }
    } finally {
        [Console]::CursorVisible = $cursorVisible
    }
}

function New-DirectoryIfMissing {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        [System.IO.Directory]::CreateDirectory($Path) | Out-Null
    }
}

function Get-NormalizedPath {
    param([Parameter(Mandatory)][string]$Path)
    try {
        return ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\', '/')
    } catch {
        return $Path.TrimEnd('\', '/')
    }
}

function Get-SafeFolderName {
    param([Parameter(Mandatory)][string]$Name)
    $safe = $Name -replace '[<>:"/\\|?*\x00-\x1F]', '_'
    $safe = $safe.Trim().TrimEnd('.', ' ')
    if ([string]::IsNullOrWhiteSpace($safe)) { return "archive" }
    return $safe
}

function Get-UniqueDirectoryPath {
    param([Parameter(Mandatory)][string]$DirectoryPath)
    if (-not (Test-Path -LiteralPath $DirectoryPath)) { return $DirectoryPath }
    # 已存在的空目录也算占用：各分配点靠「先建空目录」占名（串行预分配、并行解压）。
    # 早期这里有「空目录可复用」捷径，导致不同链的同名内层包共享同一隔离临时目录，
    # 先收割的链把目录搬走后，第二条链落位即崩溃（两个 543.zip 实测）。
    $parent = Split-Path -Parent $DirectoryPath
    $leaf = Split-Path -Leaf $DirectoryPath
    for ($i = 2; $i -lt 10000; $i++) {
        $candidate = Join-Path $parent ("{0}__{1}" -f $leaf, $i)
        if (-not (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    throw "无法为目录生成唯一名称: $DirectoryPath"
}

function Get-UniqueFilePath {
    param([Parameter(Mandatory)][string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath)) { return $FilePath }
    $parent = Split-Path -Parent $FilePath
    $leaf = Split-Path -Leaf $FilePath
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($leaf)
    $ext = [System.IO.Path]::GetExtension($leaf)
    for ($i = 2; $i -lt 10000; $i++) {
        $candidate = Join-Path $parent ("{0}__{1}{2}" -f $stem, $i, $ext)
        if (-not (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    throw "无法为文件生成唯一名称: $FilePath"
}

function Move-ExistingPathAside {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    $parent = if ($item -is [System.IO.DirectoryInfo]) { $item.Parent.FullName } else { $item.DirectoryName }
    $leaf = $item.Name
    $stem = if ($item -is [System.IO.DirectoryInfo]) { $leaf } else { [System.IO.Path]::GetFileNameWithoutExtension($leaf) }
    $ext = if ($item -is [System.IO.DirectoryInfo]) { "" } else { [System.IO.Path]::GetExtension($leaf) }
    for ($i = 2; $i -lt 10000; $i++) {
        $newLeaf = if ($item -is [System.IO.DirectoryInfo]) { "{0}__existing_{1}" -f $stem, $i } else { "{0}__existing_{1}{2}" -f $stem, $i, $ext }
        $candidate = Join-Path $parent $newLeaf
        if (-not (Test-Path -LiteralPath $candidate)) {
            Move-Item -LiteralPath $item.FullName -Destination $candidate -ErrorAction Stop
            Write-Host "  [RENAME] 目标冲突，已改名: $leaf -> $newLeaf" -ForegroundColor Yellow
            return $candidate
        }
    }
    throw "无法为冲突项生成唯一名称: $Path"
}

function Get-EntryLabel {
    param([Parameter(Mandatory)][pscustomobject]$Entry)
    switch ($Entry.Type) {
        'zip-z'    { return 'zip分卷(z01)' }
        'zip-z01'  { return 'zip分卷(z01入口)' }
        'zip-001'  { return 'zip分卷(001)' }
        '7z-001'   { return '7z分卷' }
        'rar-part' { return 'rar分卷(part1)' }
        'rar-r00'  { return 'rar分卷(r00)' }
        default    { return $Entry.Type }
    }
}

# ==================== 分类 ====================
function Get-ProfileForName {
    param([Parameter(Mandatory)][string]$BaseName)

    if ($BaseName -match '^F_\d+(__\d+)?$') { return $Profiles.FLYYZ }
    if ($BaseName -match '^Y_\d+(__\d+)?$') { return $Profiles.yecgaa }
    return $null
}

function Select-ProfileForFile {
    param([Parameter(Mandatory)][string]$DisplayName)

    $choice = Show-Menu -Title "选择管线: $DisplayName" -Options @(
        "FLYYZ - 密码 FLYYZ，重命名为 F_*",
        "yecgaa - 密码 yecgaa，重命名为 Y_*",
        "跳过 - 不处理这个文件"
    )

    switch ($choice) {
        0 { return $Profiles.FLYYZ }
        1 { return $Profiles.yecgaa }
        default { return $null }
    }
}

# ==================== 压缩包入口检测 ====================
# 剪枝枚举：递归列出 RootDir 下所有文件；位于 ExcludeDirs 内的目录整棵跳过（不进入）。
# 与"全量枚举后逐文件过滤"产出相同集合，但被排除子树（如积累大量产物的 output\）完全不被遍历。
function Get-FilesWithPrunedDirs {
    param(
        [Parameter(Mandatory)][string]$RootDir,
        [string[]]$ExcludeDirs = @()
    )

    $excludeNorm = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($ex in $ExcludeDirs) {
        if ($ex) { [void]$excludeNorm.Add((Get-NormalizedPath $ex)) }
    }

    if ($excludeNorm.Count -eq 0) {
        return @(Get-ChildItem -LiteralPath $RootDir -Recurse -File -Force -ErrorAction SilentlyContinue)
    }

    $files = New-Object 'System.Collections.Generic.List[object]'
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($RootDir)
    while ($queue.Count -gt 0) {
        $dir = $queue.Dequeue()
        foreach ($item in @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue)) {
            if ($item.PSIsContainer) {
                # reparse point（junction/符号链接）不进入：防循环，与 pwsh7 -Recurse 默认行为一致
                if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
                if (-not $excludeNorm.Contains((Get-NormalizedPath -Path $item.FullName))) { $queue.Enqueue($item.FullName) }
            } else {
                $files.Add($item)
            }
        }
    }
    return $files.ToArray()
}

function Get-ArchiveEntrypoints {
    param(
        [Parameter(Mandatory)][string]$RootDir,
        [string[]]$ExcludeDirs = @()
    )

    $allFiles = @(Get-FilesWithPrunedDirs -RootDir $RootDir -ExcludeDirs $ExcludeDirs)
    if ($allFiles.Count -eq 0) { return @() }

    $entries = New-Object 'System.Collections.Generic.List[object]'
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($file in $allFiles) {
        $name = $file.Name
        $full = $file.FullName

        if ($file.Extension -ieq '.rar') {
            if ($name -match '^(?<stem>.+?)\.part(?<part>\d+)\.rar$') {
                $partNum = 0
                [void][int]::TryParse($Matches.part, [ref]$partNum)
                if ($partNum -ne 1) { continue }
                if ($seen.Add($full)) { $entries.Add([pscustomobject]@{ Path = $full; Type = 'rar-part'; Dir = $file.DirectoryName; Base = $Matches.stem }) }
                continue
            }
            $r00 = Join-Path $file.DirectoryName ($file.BaseName + '.r00')
            $type = if (Test-Path -LiteralPath $r00) { 'rar-r00' } else { 'rar' }
            if ($seen.Add($full)) { $entries.Add([pscustomobject]@{ Path = $full; Type = $type; Dir = $file.DirectoryName; Base = $file.BaseName }) }
            continue
        }

        if ($file.Extension -ieq '.zip' -or $file.Extension -ieq '.7z') {
            $isZipSplitZ = $false
            if ($file.Extension -ieq '.zip') {
                $z01 = Join-Path $file.DirectoryName ($file.BaseName + '.z01')
                $isZipSplitZ = Test-Path -LiteralPath $z01
            }
            $type = if ($isZipSplitZ) { 'zip-z' } else { $file.Extension.TrimStart('.') }
            if ($seen.Add($full)) { $entries.Add([pscustomobject]@{ Path = $full; Type = $type; Dir = $file.DirectoryName; Base = $file.BaseName }) }
            continue
        }

        if ($name -match '^(?<stem>.+?)\.(?<fmt>7z|zip)\.(?<part>\d+)$') {
            $partNum = 0
            [void][int]::TryParse($Matches.part, [ref]$partNum)
            if ($partNum -ne 1) { continue }
            $fmt = $Matches.fmt.ToLowerInvariant()
            $type = "$fmt-001"
            if ($seen.Add($full)) { $entries.Add([pscustomobject]@{ Path = $full; Type = $type; Dir = $file.DirectoryName; Base = $Matches.stem }) }
            continue
        }

        if ($name -match '^(?<stem>.+?)\.z(?<part>\d+)$') {
            $partNum = 0
            [void][int]::TryParse($Matches.part, [ref]$partNum)
            if ($partNum -ne 1) { continue }
            $zipCandidate = Join-Path $file.DirectoryName ($Matches.stem + '.zip')
            if (Test-Path -LiteralPath $zipCandidate) {
                if ($seen.Add($zipCandidate)) { $entries.Add([pscustomobject]@{ Path = $zipCandidate; Type = 'zip-z'; Dir = $file.DirectoryName; Base = $Matches.stem }) }
            } else {
                if ($seen.Add($full)) { $entries.Add([pscustomobject]@{ Path = $full; Type = 'zip-z01'; Dir = $file.DirectoryName; Base = $Matches.stem }) }
            }
            continue
        }
    }

    return $entries.ToArray()
}

function Remove-ArchiveGroup {
    param([Parameter(Mandatory)][pscustomobject]$Entry)
    try {
        switch -Regex ($Entry.Type) {
            '^zip-z$' {
                $dir = $Entry.Dir; $base = [regex]::Escape($Entry.Base)
                Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "^$base\.z\d+$" } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
                Remove-Item -LiteralPath $Entry.Path -Force -ErrorAction SilentlyContinue
            }
            '^zip-z01$' {
                $dir = $Entry.Dir; $base = [regex]::Escape($Entry.Base)
                Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "^$base\.z\d+$" } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
                $zipPath = Join-Path $dir ($Entry.Base + '.zip')
                if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue }
                if (Test-Path -LiteralPath $Entry.Path) { Remove-Item -LiteralPath $Entry.Path -Force -ErrorAction SilentlyContinue }
            }
            '^(zip|7z)-001$' {
                $dir = $Entry.Dir; $stemEsc = [regex]::Escape($Entry.Base); $fmt = ($Entry.Type -split '-')[0]
                Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "^$stemEsc\.$fmt\.\d+$" } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
            }
            '^rar-part$' {
                $dir = $Entry.Dir; $stemEsc = [regex]::Escape($Entry.Base)
                Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "^$stemEsc\.part\d+\.rar$" } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
            }
            '^rar-r00$' {
                $dir = $Entry.Dir; $stemEsc = [regex]::Escape($Entry.Base)
                Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "^$stemEsc\.r\d\d$" } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
                $rarPath = Join-Path $dir ($Entry.Base + '.rar')
                if (Test-Path -LiteralPath $rarPath) { Remove-Item -LiteralPath $rarPath -Force -ErrorAction SilentlyContinue }
            }
            default {
                Remove-Item -LiteralPath $Entry.Path -Force -ErrorAction SilentlyContinue
            }
        }
        return $true
    } catch {
        Write-Host "  [WARN] 删除源压缩包失败: $_" -ForegroundColor Yellow
        return $false
    }
}

# 把整个分卷组改名为新基础名（保留各卷真实后缀：.zip / .z01 / .7z.001 / .part2.rar / .r00 …），
# 分组模式与 Remove-ArchiveGroup 一致。分卷解压靠文件名配套，绝不能只改组内一部分：
# 任一目标名被占用时整组退避为 <新名>__2、__3…（编号名模式 F_\d+(__\d+)? 仍可识别）；
# 中途失败自动回滚已改名的卷，避免留下残缺分卷组。成功返回 @{ Base; Count }，失败返回 $null。
function Rename-ArchiveGroup {
    param(
        [Parameter(Mandatory)][pscustomobject]$Entry,
        [Parameter(Mandatory)][string]$NewBase
    )

    $groupPattern = switch -Regex ($Entry.Type) {
        '^(zip-z|zip-z01)$' { '^{0}\.z\d+$' -f [regex]::Escape($Entry.Base) }
        '^(zip|7z)-001$'    { '^{0}\.{1}\.\d+$' -f [regex]::Escape($Entry.Base), (($Entry.Type -split '-')[0]) }
        '^rar-part$'        { '^{0}\.part\d+\.rar$' -f [regex]::Escape($Entry.Base) }
        '^rar-r00$'         { '^{0}\.r\d\d$' -f [regex]::Escape($Entry.Base) }
        default             { $null }
    }

    $members = @()
    if ($groupPattern) {
        $members += @(Get-ChildItem -LiteralPath $Entry.Dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $groupPattern })
    }
    # 主卷不在组模式内时单独计入（zip-z 的 .zip 主卷、rar-r00 的 .rar 主卷、所有单文件档）
    if ((-not $groupPattern -or (Split-Path -Leaf $Entry.Path) -notmatch $groupPattern) -and (Test-Path -LiteralPath $Entry.Path)) {
        $members += @(Get-Item -LiteralPath $Entry.Path -Force -ErrorAction SilentlyContinue)
    }
    $members = @($members | Where-Object { $null -ne $_ })
    if ($members.Count -eq 0) { return $null }

    # 各卷后缀 = 原名去掉基础名的剩余部分（组模式均以基础名字面开头，Substring 安全）
    $suffixes = @($members | ForEach-Object { $_.Name.Substring($Entry.Base.Length) })

    # 选一个全组无冲突的新基础名：优先 NewBase，任一目标被占用则整组退避 __2、__3…
    $finalBase = $null
    for ($i = 1; $i -lt 10000; $i++) {
        $candidate = if ($i -eq 1) { $NewBase } else { "{0}__{1}" -f $NewBase, $i }
        $conflict = $false
        foreach ($suffix in $suffixes) {
            if (Test-Path -LiteralPath (Join-Path $Entry.Dir ($candidate + $suffix))) { $conflict = $true; break }
        }
        if (-not $conflict) { $finalBase = $candidate; break }
    }
    if ($null -eq $finalBase) {
        Write-Host "[ERROR] 无法为压缩包组生成唯一编号名: $($Entry.Base)" -ForegroundColor Red
        return $null
    }

    $done = New-Object 'System.Collections.Generic.List[object]'
    try {
        for ($i = 0; $i -lt $members.Count; $i++) {
            $newName = $finalBase + $suffixes[$i]
            Rename-Item -LiteralPath $members[$i].FullName -NewName $newName -ErrorAction Stop
            $done.Add([pscustomobject]@{ NewPath = (Join-Path $Entry.Dir $newName); OldName = $members[$i].Name })
        }
        return [pscustomobject]@{ Base = $finalBase; Count = $members.Count }
    } catch {
        Write-Host "[ERROR] 压缩包改名失败: $($Entry.Base) - $_" -ForegroundColor Red
        foreach ($r in $done) {
            try { Rename-Item -LiteralPath $r.NewPath -NewName $r.OldName -ErrorAction Stop } catch {
                Write-Host "  [WARN] 回滚失败: $(Split-Path -Leaf $r.NewPath) -> $($r.OldName)" -ForegroundColor Yellow
            }
        }
        return $null
    }
}

# ==================== 解压包装（全部使用 WinRAR）====================
# 启动一个 WinRAR 解压进程（不等待）。返回任务句柄，由 Complete-WinRARExtract 收割。
# WinRAR.exe 是 GUI 程序，必须等进程退出才能拿到真实退出码；-or = 同名自动改名兜底；-inul = 禁错误弹窗，防无人值守卡死。
# -ilog = 把错误写进独立日志：WinRAR 解加密 7z 时，密码错误或文件损坏也可能返回 0，只有日志会如实记录。
function Start-WinRARExtract {
    param(
        [Parameter(Mandatory)][string]$ArchivePath,
        [Parameter(Mandatory)][string]$TargetDir,
        [Parameter(Mandatory)][string]$ArchiveKey
    )

    New-DirectoryIfMissing -Path $TargetDir
    $logPath = Join-Path ([System.IO.Path]::GetTempPath()) ("winrar_extract_{0}.log" -f [guid]::NewGuid().ToString('N'))
    $proc = Start-Process -FilePath $WinRarExe -ArgumentList @(
        'x',
        "`"-p$ArchiveKey`"",
        '-ibck',
        '-inul',
        "`"-ilog$logPath`"",
        '-y',
        '-or',
        "`"$(ConvertTo-PlainPath $ArchivePath)`"",
        "`"$(ConvertTo-PlainPath $TargetDir)\`""
    ) -PassThru -NoNewWindow

    # 5.1 下 Start-Process -PassThru 的进程对象若不先取一次句柄，退出后 .ExitCode 会变 $null
    # （$null -ne 0 判真 → 误报解压失败、放弃删源）。读一次 .Handle 强制保留内核句柄，
    # 使 WaitForExit()/ExitCode 在 5.1 与 7 下都可靠。
    try { $null = $proc.Handle } catch { }

    return [pscustomobject]@{ Proc = $proc; ArchivePath = $ArchivePath; TargetDir = $TargetDir; LogPath = $logPath }
}

# 按内容判断是否 zip：开头是 PK，或开头不是 7z/rar 且尾部有 zip 结束记录（隐写在视频/图片后面的 zip）。
function Test-IsZipArchive {
    param([Parameter(Mandatory)][string]$Path)

    $fs = $null
    try {
        $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $latin1 = [System.Text.Encoding]::GetEncoding(28591)   # 字节与字符一一对应，可直接按字符串检索
        $buf = New-Object byte[] 65557
        $head = $latin1.GetString($buf, 0, $fs.Read($buf, 0, 4))
        if ($head.StartsWith('PK', [System.StringComparison]::Ordinal)) { return $true }
        if ($head -ceq 'Rar!' -or $head -ceq ("7z" + [char]0xBC + [char]0xAF)) { return $false }
        [void]$fs.Seek(-[Math]::Min($fs.Length, $buf.Length), [System.IO.SeekOrigin]::End)
        $len = 0
        while (($n = $fs.Read($buf, $len, $buf.Length - $len)) -gt 0) { $len += $n }
        return $latin1.GetString($buf, 0, $len).Contains("PK" + [char]5 + [char]6)
    } catch {
        return $false
    } finally {
        if ($null -ne $fs) { $fs.Dispose() }
    }
}

# 等待解压进程退出并校验结果：退出码为 0、错误日志为空（zip 除外）、确实解出了内容，三者缺一不可。
function Complete-WinRARExtract {
    param([Parameter(Mandatory)][pscustomobject]$ExtractJob)

    $proc = $ExtractJob.Proc
    if ($null -eq $proc) { return $false }
    $proc.WaitForExit()

    # 取出错误日志的最后一行并删除日志文件；没有错误时 WinRAR 不会创建它
    $lastError = $null
    if ($ExtractJob.LogPath -and (Test-Path -LiteralPath $ExtractJob.LogPath)) {
        try {
            $lastError = [System.IO.File]::ReadAllLines($ExtractJob.LogPath) | Where-Object { $_.Trim() } | Select-Object -Last 1
        } catch { }
        if (-not $lastError) { $lastError = '（错误日志无法读取）' }
        Remove-Item -LiteralPath $ExtractJob.LogPath -Force -ErrorAction SilentlyContinue
    }

    if ($proc.ExitCode -ne 0) { return $false }

    # 加密 7z（尤其"仅存储"方式）密码错误或文件损坏时，WinRAR 会返回 0 并留下空文件夹或部分文件，
    # 退出码与"解出了内容"两项检查都会被骗过而误删源文件，只有错误日志可靠。
    # zip 则相反：退出码可靠，日志反而会误报——隐写工具会在文件尾部写入假的 RAR 签名，
    # WinRAR 正常解出 zip 的同时也会记一条"主压缩文件头已损坏"。
    if ($lastError -and -not (Test-IsZipArchive -Path $ExtractJob.ArchivePath)) {
        Write-Host "  [FAIL] 退出码 0 但 WinRAR 记录了错误（密码错误或文件损坏）: $(Split-Path -Leaf $ExtractJob.ArchivePath)" -ForegroundColor Red
        Write-Host "         $($lastError.Trim())" -ForegroundColor DarkGray
        return $false
    }

    # 头加密 7z（-mhe=on）遇错误密码时 WinRAR 仍返回退出码 0 却什么都不解，
    # 单看退出码会误判成功并误删源文件。故追加校验：必须真的解出了内容。
    # 调用方传入的 TargetDir 是新建的隔离空目录，目录内任何条目都来自本次解压。
    $extracted = @(Get-ChildItem -LiteralPath $ExtractJob.TargetDir -Force -ErrorAction SilentlyContinue)
    if ($extracted.Count -eq 0) {
        Write-Host "  [FAIL] 退出码 0 但未解出任何文件（疑似密码错误或头加密包无法读取）: $(Split-Path -Leaf $ExtractJob.ArchivePath)" -ForegroundColor Red
        return $false
    }

    return $true
}

# 源压缩包总字节数（分卷计全组，分组模式与 Remove-ArchiveGroup 一致），仅用于进度估算。
function Get-ArchiveGroupBytes {
    param([Parameter(Mandatory)][pscustomobject]$Entry)

    $total = [long]0
    try {
        $groupPattern = switch -Regex ($Entry.Type) {
            '^(zip-z|zip-z01)$' { '^{0}\.z\d+$' -f [regex]::Escape($Entry.Base) }
            '^(zip|7z)-001$'    { '^{0}\.{1}\.\d+$' -f [regex]::Escape($Entry.Base), (($Entry.Type -split '-')[0]) }
            '^rar-part$'        { '^{0}\.part\d+\.rar$' -f [regex]::Escape($Entry.Base) }
            '^rar-r00$'         { '^{0}\.r\d\d$' -f [regex]::Escape($Entry.Base) }
            default             { $null }
        }
        if ($groupPattern) {
            foreach ($f in @(Get-ChildItem -LiteralPath $Entry.Dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $groupPattern })) { $total += $f.Length }
        }
        # 主卷不在组模式内时单独计入（zip-z 的 .zip 主卷、rar-r00 的 .rar 主卷、所有单文件档）
        if ((-not $groupPattern -or (Split-Path -Leaf $Entry.Path) -notmatch $groupPattern) -and (Test-Path -LiteralPath $Entry.Path)) {
            $total += (Get-Item -LiteralPath $Entry.Path -Force -ErrorAction SilentlyContinue).Length
        }
    } catch { }
    return $total
}

# 字符串在终端的显示宽度：CJK/全角字符按 2 列计，其余按 1 列。
# Write-Progress（PS7 默认 Minimal 单行视图）按 .NET 字符数布局，会低估全角宽度、导致进度条换行错乱，
# 故需按真实显示宽度截断文本。
function Get-DisplayWidth {
    param([string]$Text)
    if (-not $Text) { return 0 }
    $w = 0
    foreach ($ch in $Text.ToCharArray()) {
        $c = [int]$ch
        if (($c -ge 0x1100 -and $c -le 0x115F) -or ($c -ge 0x2E80 -and $c -le 0x303E) -or
            ($c -ge 0x3041 -and $c -le 0x33FF) -or ($c -ge 0x3400 -and $c -le 0x4DBF) -or
            ($c -ge 0x4E00 -and $c -le 0x9FFF) -or ($c -ge 0xA000 -and $c -le 0xA4CF) -or
            ($c -ge 0xAC00 -and $c -le 0xD7A3) -or ($c -ge 0xF900 -and $c -le 0xFAFF) -or
            ($c -ge 0xFE30 -and $c -le 0xFE4F) -or ($c -ge 0xFF00 -and $c -le 0xFF60) -or
            ($c -ge 0xFFE0 -and $c -le 0xFFE6)) { $w += 2 } else { $w += 1 }
    }
    return $w
}

# 按显示宽度截断字符串，超出部分以省略号 … 收尾（… 计 1 列）。
function Limit-DisplayWidth {
    param([string]$Text, [int]$MaxWidth)
    if (-not $Text -or $MaxWidth -le 0) { return '' }
    if ((Get-DisplayWidth $Text) -le $MaxWidth) { return $Text }
    $sb = [System.Text.StringBuilder]::new()
    $w = 0
    foreach ($ch in $Text.ToCharArray()) {
        $cw = Get-DisplayWidth ([string]$ch)
        if ($w + $cw -gt $MaxWidth - 1) { break }
        [void]$sb.Append($ch)
        $w += $cw
    }
    return $sb.ToString() + [char]0x2026
}

# 进度条输出：PS7 下临时把 MaxWidth 设为调用方算好的补偿值（抵消 CJK 宽度赤字），
# 保持 Minimal 单行视图（不用 Classic 以免产生保留区块空白、顶掉日志）。
# Windows PowerShell 5.1 没有 $PSStyle，只有占用底部保留区的经典进度条——它与 CJK 全角日志
# 叠加时会错位重绘（字符重影、日志被顶掉），又无法像 PS7 那样压窄 MaxWidth 规避。进度仅为估算
# 显示、不参与成败判定，故 5.1 下整体不渲染进度，靠每个包的 [EXTRACT] 日志即可。
function Write-ClassicProgress {
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Activity,
        [string]$Status = '',
        [int]$PercentComplete = 0,
        [switch]$Completed,
        [int]$MaxWidth = 120
    )

    if ($null -eq $PSStyle -or $null -eq $PSStyle.Progress) { return }

    $oldMaxWidth = $PSStyle.Progress.MaxWidth
    try {
        $PSStyle.Progress.MaxWidth = [Math]::Max(18, $MaxWidth)
        if ($Completed) {
            Write-Progress -Id $Id -Activity $Activity -Completed
        } else {
            Write-Progress -Id $Id -Activity $Activity -Status $Status -PercentComplete $PercentComplete
        }
    } finally {
        $PSStyle.Progress.MaxWidth = $oldMaxWidth
    }
}

# 解压进度（仅估算显示）：已解出字节 ÷ 源压缩包字节。本仓库内容多为已压缩媒体（接近 store 存储），
# 估算接近真实；压缩比偏离 1 时仅供参考，上限钳 99%。成败判定与本函数无关，一律以退出码 + 空解压防护为准。
# "当前文件"取目标目录里创建时间最新的文件——WinRAR 解压完成会把修改时间恢复为档内时间戳，
# 创建时间才反映真实解压时刻。
# PS7 Minimal 视图按 .NET 字符数为状态栏补空格，低估 CJK 全角宽度后把右方括号挤到下一行。
# 修复方式：保留 Minimal（不用 Classic 以免产生保留区块空白），但把 MaxWidth 减去
# activity+status 的 CJK 宽度赤字（显示宽度 − 字符数），使实际渲染宽度回落到窗口列宽以内。
function Show-ExtractionProgress {
    param([object[]]$InFlightItems = @())

    # 5.1 渲染不了单行进度（见 Write-ClassicProgress）：直接跳过，省去每 300ms 的无谓目录枚举
    if ($null -eq $PSStyle -or $null -eq $PSStyle.Progress) { return }

    $cols = 120
    try { $ww = $Host.UI.RawUI.WindowSize.Width; if ($ww -gt 0) { $cols = $ww } } catch { }
    $budget = [Math]::Max(40, [Math]::Min($cols, 120) - 1)

    foreach ($item in $InFlightItems) {
        $done = [long]0
        $latest = $null
        $latestTime = [datetime]::MinValue
        try {
            $dirInfo = [System.IO.DirectoryInfo]::new($item.ExtractJob.TargetDir)
            foreach ($f in $dirInfo.EnumerateFiles('*', [System.IO.SearchOption]::AllDirectories)) {
                $done += $f.Length
                if ($f.CreationTimeUtc -gt $latestTime) { $latestTime = $f.CreationTimeUtc; $latest = $f.Name }
            }
        } catch { }
        $pct = if ($item.TotalBytes -gt 0) { [Math]::Min(99, [int](100 * $done / $item.TotalBytes)) } else { 0 }

        $activity = Limit-DisplayWidth -Text $item.Label -MaxWidth ([Math]::Max(16, [int]($budget * 0.5)))
        $head = "约 {0}%（{1:N1} / {2:N1} MB）" -f $pct, ($done / 1MB), ($item.TotalBytes / 1MB)
        $statusRoom = [Math]::Max(8, $budget - (Get-DisplayWidth $activity) - 3)
        $status = $head
        if ($latest) {
            $nameRoom = $statusRoom - (Get-DisplayWidth $head) - 3
            if ($nameRoom -ge 4) { $status = $head + ' · ' + (Limit-DisplayWidth -Text $latest -MaxWidth $nameRoom) }
        }
        $status = Limit-DisplayWidth -Text $status -MaxWidth $statusRoom

        # PS7 MaxWidth 补偿：deficit = 文本真实显示宽度 − .NET 字符数（即全角字被多占的列数）
        $deficit = ((Get-DisplayWidth $activity) - $activity.Length) + ((Get-DisplayWidth $status) - $status.Length)
        $maxWidth = [Math]::Max(18, $cols - $deficit - 2)
        Write-ClassicProgress -Id $item.ProgressId -Activity $activity -Status $status -PercentComplete $pct -MaxWidth $maxWidth
    }
}

# 收割在飞队列的队头任务：等待其进程退出（期间每 300ms 刷新全部在飞任务的进度条）并校验结果。
function Complete-OldestExtraction {
    param([Parameter(Mandatory)][System.Collections.Generic.Queue[object]]$InFlight)

    $oldest = $InFlight.Peek()
    $proc = $oldest.ExtractJob.Proc
    while ($null -ne $proc -and -not $proc.WaitForExit(300)) {
        Show-ExtractionProgress -InFlightItems $InFlight.ToArray()
    }
    [void]$InFlight.Dequeue()
    Write-ClassicProgress -Id $oldest.ProgressId -Activity $oldest.Label -Completed
    $ok = Complete-WinRARExtract -ExtractJob $oldest.ExtractJob
    return [pscustomobject]@{ Task = $oldest.Task; Success = $ok; ExitCode = $(if ($null -ne $proc) { $proc.ExitCode }) }
}

# 批量解压调度：窗口内最多 ThrottleLimit 个 WinRAR 并发，结果严格按提交顺序收割。
# ThrottleLimit=1 时退化为"启动→等待→下一个"，与逐个同步解压完全等价。
# 等待期间以 Write-Progress 显示各在飞任务的估算进度（百分比 + 当前解压文件）。
# 任务对象需含 Entry / TargetDir / ArchiveKey（TargetDir 必须是调用方预创建的唯一隔离目录），
# 返回 [{ Task; Success; ExitCode }]，顺序与输入一致。所有移动/删除等落位操作由调用方在收割后串行执行。
function Invoke-ExtractionBatch {
    param(
        [object[]]$Tasks = @(),
        [int]$ThrottleLimit = 1
    )

    if ($Tasks.Count -eq 0) { return @() }
    $limit = [Math]::Max(1, $ThrottleLimit)
    $results = New-Object 'System.Collections.Generic.List[object]'
    $inFlight = New-Object 'System.Collections.Generic.Queue[object]'
    $submitted = 0

    foreach ($task in $Tasks) {
        while ($inFlight.Count -ge $limit) {
            $results.Add((Complete-OldestExtraction -InFlight $inFlight))
        }
        $submitted++
        Write-Host "[EXTRACT] ($(Get-EntryLabel -Entry $task.Entry)) $(Split-Path -Leaf $task.Entry.Path) -> $(ConvertTo-PlainPath $task.TargetDir)" -ForegroundColor Yellow
        $extractJob = Start-WinRARExtract -ArchivePath $task.Entry.Path -TargetDir $task.TargetDir -ArchiveKey $task.ArchiveKey
        $label = "解压 [{0}/{1}] {2}" -f $submitted, $Tasks.Count, (Split-Path -Leaf $task.Entry.Path)
        $totalBytes = Get-ArchiveGroupBytes -Entry $task.Entry
        $inFlight.Enqueue([pscustomobject]@{
            Task       = $task
            ExtractJob = $extractJob
            ProgressId = $submitted
            Label      = $label
            TotalBytes = $totalBytes
        })
    }
    while ($inFlight.Count -gt 0) {
        $results.Add((Complete-OldestExtraction -InFlight $inFlight))
    }

    return $results.ToArray()
}

# smart 落位（解压成功后）：tmp 顶层含文件夹则把各项铺到 OutputDir；全是文件则整体改名为同名目录。
# 目标冲突一律改名让位，绝不覆盖。必须在主线程串行调用（check-then-act 不可并发）。
function Move-SmartExtractedContent {
    param(
        [Parameter(Mandatory)][string]$TmpDir,
        [Parameter(Mandatory)][string]$OutputDir,
        [Parameter(Mandatory)][string]$BaseName
    )

    $items = @(Get-ChildItem -LiteralPath $TmpDir -Force -ErrorAction SilentlyContinue)
    $hasFolder = @($items | Where-Object { $_.PSIsContainer }).Count -gt 0

    if ($hasFolder) {
        Write-Host "  [SMART] 根目录含文件夹，直接铺到 output" -ForegroundColor DarkGray
        foreach ($item in $items) {
            $dest = Join-Path $OutputDir $item.Name
            if (Test-Path -LiteralPath $dest) { [void](Move-ExistingPathAside -Path $dest) }
            Move-Item -LiteralPath $item.FullName -Destination $dest -ErrorAction Stop
        }
        Remove-Item -LiteralPath $TmpDir -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        $dest = Get-UniqueDirectoryPath -DirectoryPath (Join-Path $OutputDir $BaseName)
        Write-Host "  [SMART] 根目录无文件夹，解压到同名目录: $(Split-Path -Leaf $dest)" -ForegroundColor DarkGray
        Move-Item -LiteralPath $TmpDir -Destination $dest -ErrorAction Stop
    }
}

# 最终层落位（串行）：把隔离临时目录的全部内容移入 output\<编号名>\；不做 smart 结构判断。
# 链内多个内层压缩包共用同一个编号名目录，条目冲突时把既有项改名让位。必须在主线程串行调用。
function Move-ExtractedContentIntoNamedDir {
    param(
        [Parameter(Mandatory)][string]$TmpDir,
        [Parameter(Mandatory)][string]$TargetDir
    )

    New-DirectoryIfMissing -Path $TargetDir
    foreach ($item in @(Get-ChildItem -LiteralPath $TmpDir -Force -ErrorAction SilentlyContinue)) {
        $dest = Join-Path $TargetDir $item.Name
        if (Test-Path -LiteralPath $dest) { [void](Move-ExistingPathAside -Path $dest) }
        Move-Item -LiteralPath $item.FullName -Destination $dest -ErrorAction Stop
    }
    Remove-Item -LiteralPath $TmpDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ==================== 管线处理 ====================
# 手动分类初始来源并统一编号：单文件按实际格式改名（F_1.zip、F_2.7z；需要先切出来的保留原后缀），
# 分卷整组改名并保留真实扩展名（F_4.zip+F_4.z01…）。
# 已是编号名的来源属上次运行遗留，主流程按名字前缀直接处理，不重复询问。
function Convert-ClassifiedSources {
    param([string[]]$ExcludeDirs)

    $sources = @(Get-SourceArchives -ExcludeDirs $ExcludeDirs -ReportVideo |
        Where-Object { $null -eq (Get-ProfileForName -BaseName $_.Entry.Base) })
    if ($sources.Count -eq 0) {
        Write-Host "未发现待分类的压缩包" -ForegroundColor Gray
        return
    }

    # 先把所有来源逐个问完（.mp4 在前）：补零宽度取决于每组总数，必须在改名前确定。
    $classified = @()
    $skipped = 0
    $isMp4 = { [System.IO.Path]::GetExtension($_.Entry.Path) -ieq '.mp4' }
    foreach ($archive in @($sources | Where-Object $isMp4) + @($sources | Where-Object { -not (& $isMp4) })) {
        $leaf = Split-Path -Leaf $archive.Entry.Path
        $archiveProfile = Select-ProfileForFile -DisplayName "$leaf（$(Get-ArchiveLabel $archive)）"
        if ($null -eq $archiveProfile) { $skipped++; continue }
        $classified += [pscustomobject]@{ Archive = $archive; Profile = $archiveProfile }
    }

    $groupCounts = @{}
    foreach ($item in $classified) {
        if (-not $groupCounts.ContainsKey($item.Profile.Key)) { $groupCounts[$item.Profile.Key] = 0 }
        $groupCounts[$item.Profile.Key]++
    }

    $summary = @()
    foreach ($key in @($groupCounts.Keys | Sort-Object)) {
        $summary += "{0} x {1}" -f $Profiles[$key].Display, $groupCounts[$key]
    }
    if ($skipped -gt 0) { $summary += "跳过 x $skipped" }
    Write-Host "[CLASSIFY] $($summary -join '，')" -ForegroundColor Cyan

    # 组内数量决定补零宽度：1-9 个不补零，10-99 个两位（F_01），100+ 三位，以此类推。
    $counters = @{}
    foreach ($item in $classified) {
        $key = $item.Profile.Key
        if (-not $counters.ContainsKey($key)) { $counters[$key] = 0 }
        $counters[$key]++
        $width = ([string]$groupCounts[$key]).Length
        $newBase = "{0}_{1}" -f $item.Profile.Prefix, $counters[$key].ToString("D$width")
        $entry = $item.Archive.Entry
        $hidden = $item.Archive.Hidden
        $oldLeaf = Split-Path -Leaf $entry.Path

        if ($hidden) {
            $ext = [System.IO.Path]::GetExtension($oldLeaf)
            if (-not $hidden.NeedCarve -and @('.zip', '.7z', '.rar') -notcontains $ext) { $ext = ".$($hidden.Kind)" }
            $newPath = Get-UniqueFilePath -FilePath (Join-Path $entry.Dir ($newBase + $ext))
            try {
                Rename-Item -LiteralPath $entry.Path -NewName (Split-Path -Leaf $newPath) -ErrorAction Stop
                Write-Host "[RENAME] $oldLeaf -> $(Split-Path -Leaf $newPath) [$($item.Profile.Display)]" -ForegroundColor Green
            } catch {
                Write-Host "[ERROR] 重命名失败: $oldLeaf - $_" -ForegroundColor Red
            }
        } else {
            # 失败时 Rename-ArchiveGroup 已输出错误并回滚，保留原名（主流程会按未分类跳过，下次可重试）
            $renamed = Rename-ArchiveGroup -Entry $entry -NewBase $newBase
            if ($null -ne $renamed) {
                $volNote = if ($renamed.Count -gt 1) { "（整组 $($renamed.Count) 卷）" } else { "" }
                Write-Host "[RENAME] $oldLeaf -> $($renamed.Base + $oldLeaf.Substring($entry.Base.Length))$volNote [$($item.Profile.Display)]" -ForegroundColor Green
            }
        }
    }
}

# 跨链分卷重组：有的来源打包法是「内层先切分卷（zip/7z/rar 各式），再把每一卷单独包一层
# zip 伪装成 mp4」。stage0 的隔离目录会把同一分卷组拆散到多个 output0\<入口名>\，下一层从
# 入口卷解压时因找不到后续卷而失败（WinRAR 无跨目录找卷能力，实测 exit=6 且零产出）。
# 故在下一层扫描前把分散的同组分卷移动到入口卷所在目录聚齐，并把贡献链的清理条目并入
# 宿主链——整组解压成功才删除全部相关源，失败则全部保留，与链式清理模型一致。
# 保守护栏（命中即整组不动并 [WARN]，维持「失败保源」现状，绝不冒误删风险）：
#   - 组内找不到入口卷（.zip/.rar 主卷或 .001/part1 首卷）；
#   - 同组同名卷出现在多个目录（无法判断哪份为准）；
#   - 贡献目录里除本组卷外还有其他文件（罕见混装，并链会引入误删风险）。
# 移动中途失败不回滚：组不完整会让最终层失败、宿主链保留全部已并入的源，重跑可续。
function Merge-SplitVolumeGroups {
    param([object[]]$Jobs = @())

    if ($Jobs.Count -lt 2) { return @($Jobs) }

    # 第一遍：收集所有 job 目录（递归）里的分卷成员，按「类型|组名」分组。
    # 后续卷直接入组；.zip/.rar 主卷暂存，仅当同组后续卷存在时才纳入（单个 zip/rar 不是分卷）。
    $groups = @{}
    $mains  = @{}
    foreach ($job in $Jobs) {
        if (-not $job.Stage0Dir -or -not (Test-Path -LiteralPath $job.Stage0Dir)) { continue }
        foreach ($f in @(Get-ChildItem -LiteralPath $job.Stage0Dir -Recurse -File -Force -ErrorAction SilentlyContinue)) {
            $name = $f.Name
            $key = $null; $part = -1; $isMain = $false
            if ($name -match '^(?<stem>.+?)\.(?<fmt>zip|7z)\.(?<part>\d+)$') {
                $key = "001|{0}|{1}" -f $Matches.fmt.ToLowerInvariant(), $Matches.stem
                [void][int]::TryParse($Matches.part, [ref]$part)
            } elseif ($name -match '^(?<stem>.+?)\.z(?<part>\d+)$') {
                $key = "z|{0}" -f $Matches.stem
                [void][int]::TryParse($Matches.part, [ref]$part)
            } elseif ($name -match '^(?<stem>.+?)\.part(?<part>\d+)\.rar$') {
                $key = "part|{0}" -f $Matches.stem
                [void][int]::TryParse($Matches.part, [ref]$part)
            } elseif ($name -match '^(?<stem>.+?)\.r\d\d$') {
                $key = "r|{0}" -f $Matches.stem
                $part = 2
            } elseif ($f.Extension -ieq '.zip') {
                $key = "z|{0}" -f $f.BaseName; $isMain = $true
            } elseif ($f.Extension -ieq '.rar') {
                $key = "r|{0}" -f $f.BaseName; $isMain = $true
            } else { continue }

            $member = [pscustomobject]@{ Job = $job; File = $f; Part = $part; IsMain = $isMain }
            $table = if ($isMain) { $mains } else { $groups }
            if (-not $table.ContainsKey($key)) { $table[$key] = New-Object 'System.Collections.Generic.List[object]' }
            $table[$key].Add($member)
        }
    }

    # 第二遍：对跨多个 job 的组做护栏检查，通过则移卷聚齐并合并链
    $removedDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($key in @($groups.Keys)) {
        $members = New-Object 'System.Collections.Generic.List[object]'
        $members.AddRange($groups[$key])
        if ($mains.ContainsKey($key)) { $members.AddRange($mains[$key]) }

        $jobsByDir = @{}
        foreach ($m in $members) { $jobsByDir[(Get-NormalizedPath $m.Job.Stage0Dir)] = $m.Job }
        if ($jobsByDir.Count -lt 2) { continue }

        $parts = $key -split '\|'
        $kind = $parts[0]
        $stem = $parts[-1]

        $dup = @($members | Group-Object { $_.File.Name } | Where-Object { $_.Count -gt 1 })
        if ($dup.Count -gt 0) {
            Write-Host "[WARN] 分卷组 $stem 存在重名卷（$($dup[0].Name)），跳过重组" -ForegroundColor Yellow
            continue
        }

        $entryMember = $null
        if ($kind -eq 'z' -or $kind -eq 'r') {
            $entryMember = @($members | Where-Object { $_.IsMain }) | Select-Object -First 1
            if ($null -eq $entryMember -and $kind -eq 'z') {
                # 无 .zip 主卷的 PKZIP 分卷：入口是 .z01（与 Get-ArchiveEntrypoints 的 zip-z01 一致）
                $entryMember = @($members | Where-Object { $_.Part -eq 1 }) | Select-Object -First 1
            }
        } else {
            $entryMember = @($members | Where-Object { $_.Part -eq 1 }) | Select-Object -First 1
        }
        if ($null -eq $entryMember) {
            Write-Host "[WARN] 分卷组 $stem 缺少入口卷，跳过重组" -ForegroundColor Yellow
            continue
        }

        $hostJob = $entryMember.Job
        $hostDirKey = Get-NormalizedPath $hostJob.Stage0Dir
        $hostDir = $entryMember.File.DirectoryName

        $memberPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($m in $members) { [void]$memberPaths.Add((Get-NormalizedPath $m.File.FullName)) }
        $contribJobs = @($jobsByDir.Keys | Where-Object { $_ -ne $hostDirKey } | ForEach-Object { $jobsByDir[$_] })
        $blocked = $false
        foreach ($cj in $contribJobs) {
            foreach ($f in @(Get-ChildItem -LiteralPath $cj.Stage0Dir -Recurse -File -Force -ErrorAction SilentlyContinue)) {
                if (-not $memberPaths.Contains((Get-NormalizedPath $f.FullName))) {
                    Write-Host "[WARN] 分卷组 $stem 的贡献目录 $($cj.Name) 含组外文件（$($f.Name)），跳过重组" -ForegroundColor Yellow
                    $blocked = $true
                    break
                }
            }
            if ($blocked) { break }
        }
        if ($blocked) { continue }

        Write-Host "[REGROUP] 分卷组 ${stem}: 跨 $($jobsByDir.Count) 条链聚合到 $($hostJob.Name)" -ForegroundColor Cyan
        foreach ($m in @($members | Where-Object { (Get-NormalizedPath $_.Job.Stage0Dir) -ne $hostDirKey })) {
            try {
                Move-Item -LiteralPath $m.File.FullName -Destination (Join-Path $hostDir $m.File.Name) -ErrorAction Stop
                Write-Host "  [MOVE] $($m.Job.Name)\$($m.File.Name) -> $($hostJob.Name)\" -ForegroundColor DarkGray
            } catch {
                Write-Host "  [ERROR] 移动分卷失败: $($m.File.Name) - $_" -ForegroundColor Red
            }
        }
        foreach ($cj in $contribJobs) {
            $hostJob.CleanupEntries = @(@($hostJob.CleanupEntries) + @($cj.CleanupEntries) | Where-Object { $null -ne $_ })
            [void]$removedDirs.Add((Get-NormalizedPath $cj.Stage0Dir))
            Write-Host "  [MERGE] 链 $($cj.Name) 并入 $($hostJob.Name)" -ForegroundColor DarkGray
        }
    }

    if ($removedDirs.Count -eq 0) { return @($Jobs) }
    return @($Jobs | Where-Object { -not $removedDirs.Contains((Get-NormalizedPath $_.Stage0Dir)) })
}

function Remove-EmptyDirs {
    param(
        [Parameter(Mandatory)][string]$Root,
        [string[]]$ProtectDirs = @()
    )

    $protectNorm = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $ProtectDirs) {
        if ($p) { [void]$protectNorm.Add((Get-NormalizedPath $p)) }
    }

    # 收集时即跳过受保护子树与 reparse point，不再全量枚举后过滤
    $allDirs = New-Object 'System.Collections.Generic.List[object]'
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($Root)
    while ($queue.Count -gt 0) {
        $dir = $queue.Dequeue()
        foreach ($item in @(Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
            if ($protectNorm.Contains((Get-NormalizedPath -Path $item.FullName))) { continue }
            $allDirs.Add($item.FullName)
            $queue.Enqueue($item.FullName)
        }
    }

    # 从深到浅删除：子目录删空后父目录才会显空
    $sorted = @($allDirs.ToArray() | Sort-Object { $_.Split('\').Count } -Descending)

    $count = 0
    foreach ($dir in $sorted) {
        $isEmpty = $false
        # 判空取首项短路即可；枚举器必须及时释放，否则目录句柄会挡住随后的删除
        $enum = $null
        try {
            $enum = [System.IO.Directory]::EnumerateFileSystemEntries($dir).GetEnumerator()
            $isEmpty = -not $enum.MoveNext()
        } catch {
        } finally {
            if ($null -ne $enum) { $enum.Dispose() }
        }
        if ($isEmpty) {
            try { Remove-Item -LiteralPath $dir -Force -ErrorAction Stop; $count++ } catch { }
        }
    }
    if ($count -gt 0) { Write-Host "  [OK] 清理了 $count 个空文件夹" -ForegroundColor Green }
}

# ==================== 循环解压引擎（以 auto.ps1 为准，其他脚本里是它的副本） ====================
# 本身就是压缩包结构、但不该拆开的正常文件
$NeverUnpackExt = @(
    '.docx', '.docm', '.dotx', '.xlsx', '.xlsm', '.xlsb', '.xltx', '.pptx', '.pptm', '.ppsx', '.vsdx',
    '.doc', '.xls', '.ppt', '.odt', '.ods', '.odp', '.epub', '.pdf', '.cbz', '.cbr', '.cb7',
    '.crx', '.xpi', '.nex', '.vsix', '.nupkg', '.whl', '.egg', '.kmz', '.3mf', '.usdz', '.sketch',
    '.osz', '.osk', '.mcpack', '.mcworld', '.mcaddon', '.mrpack', '.pk3', '.love'
)
# 出现这些程序/游戏数据文件，说明已经是最终内容，不再往下拆
$ProgramExt = @(
    '.exe', '.dll', '.so', '.dylib', '.msi', '.msix', '.appx', '.msixbundle', '.appxbundle', '.sys', '.com', '.scr',
    '.apk', '.apks', '.xapk', '.aab', '.ipa', '.jar', '.war', '.pak', '.rpa', '.rpyc', '.xp3', '.pck',
    '.assets', '.ress', '.unity3d', '.ucas', '.utoc', '.rgssad', '.rgss2a', '.rgss3a', '.rvdata2'
)
$ImageExt = @('.jpg', '.jpeg', '.png', '.gif', '.bmp', '.webp')

function Read-StreamBytes {
    param([Parameter(Mandatory)][System.IO.Stream]$Stream, [long]$Position, [int]$Count)
    $n = [int][Math]::Max(0, [Math]::Min([long]$Count, $Stream.Length - $Position))
    $buf = New-Object byte[] $n
    $Stream.Position = $Position
    $read = 0
    while ($read -lt $n) {
        $k = $Stream.Read($buf, $read, $n - $read)
        if ($k -le 0) { break }
        $read += $k
    }
    return , $buf
}

# 大端整数（mp4 / mkv 的长度字段）
function ConvertFrom-BigEndian {
    param([byte[]]$Bytes, [int]$Offset, [int]$Count)
    $v = [long]0
    for ($i = 0; $i -lt $Count; $i++) { $v = $v * 256 + $Bytes[$Offset + $i] }
    return $v
}

# Latin1 字节与字符一一映射，可直接用字符串方法比较和检索字节签名
$Latin1 = [System.Text.Encoding]::GetEncoding(28591)
$Sig7z  = "7z" + [char]0xBC + [char]0xAF + "'" + [char]0x1C
$SigRar = "Rar!" + [char]0x1A + [char]0x07
$SigZip = "PK" + [char]3 + [char]4

function Get-ArchiveMagic {
    param([byte[]]$Bytes, [int]$Offset = 0)
    if ($null -eq $Bytes -or $Bytes.Length -lt $Offset + 6) { return $null }
    $s = $Latin1.GetString($Bytes, $Offset, 6)
    if ($s -ceq $Sig7z) { return '7z' }
    if ($s -ceq $SigRar) { return 'rar' }
    if ($s.StartsWith($SigZip, [System.StringComparison]::Ordinal)) { return 'zip' }
    return $null
}

# 在 mkv 里找附件形式的压缩包：依次走 Segment 的子元素，定位 Attachments -> AttachedFile -> FileData。
# mkvmerge 把附件放在视频数据之前，zip 的尾部目录离文件末尾很远，WinRAR 打不开，必须切出来。
function Find-MkvAttachment {
    param([Parameter(Mandatory)][System.IO.Stream]$Stream)

    $readElement = {
        param([long]$Pos)
        $b = Read-StreamBytes -Stream $Stream -Position $Pos -Count 12
        if ($b.Length -lt 2 -or $b[0] -eq 0) { return $null }
        $idLen = 1; $mask = 0x80
        while (-not ($b[0] -band $mask)) { $mask = $mask -shr 1; $idLen++ }
        if ($idLen -gt 4 -or $b.Length -le $idLen -or $b[$idLen] -eq 0) { return $null }
        $szLen = 1; $mask = 0x80
        while (-not ($b[$idLen] -band $mask)) { $mask = $mask -shr 1; $szLen++ }
        if ($b.Length -lt $idLen + $szLen) { return $null }
        $size = [long]($b[$idLen] -band ($mask - 1)); $allOnes = ($size -eq $mask - 1)
        for ($i = 1; $i -lt $szLen; $i++) { $x = $b[$idLen + $i]; $size = $size * 256 + $x; if ($x -ne 255) { $allOnes = $false } }
        $data = $Pos + $idLen + $szLen
        # 全 1 表示长度未知（直播流），按延伸到文件末尾处理
        if ($allOnes) { $size = $Stream.Length - $data }
        return [pscustomobject]@{ Id = (ConvertFrom-BigEndian $b 0 $idLen); Data = $data; Size = $size; End = $data + $size }
    }

    $ebml = & $readElement 0
    if ($null -eq $ebml) { return $null }
    $segment = & $readElement $ebml.End
    if ($null -eq $segment -or $segment.Id -ne 0x18538067) { return $null }

    $pos = $segment.Data
    while ($pos -lt $Stream.Length) {
        $el = & $readElement $pos
        if ($null -eq $el) { return $null }
        if ($el.Id -eq 0x1941A469) {
            $filePos = $el.Data
            while ($filePos -lt $el.End) {
                $file = & $readElement $filePos
                if ($null -eq $file) { return $null }
                $subPos = $file.Data
                while ($file.Id -eq 0x61A7 -and $subPos -lt $file.End) {
                    $sub = & $readElement $subPos
                    if ($null -eq $sub) { return $null }
                    if ($sub.Id -eq 0x465C) {
                        $kind = Get-ArchiveMagic (Read-StreamBytes -Stream $Stream -Position $sub.Data -Count 8)
                        if ($kind) { return [pscustomobject]@{ Kind = $kind; Offset = $sub.Data; Length = $sub.Size; How = 'mkv 附件'; NeedCarve = $true } }
                    }
                    $subPos = $sub.End
                }
                $filePos = $file.End
            }
        }
        $pos = $el.End
    }
    return $null
}

# 只看内容判断文件是否是（或藏着）压缩包。返回 Kind(zip/7z/rar)、Offset/Length（压缩包所在区间）、
# How（识别依据）、NeedCarve（WinRAR 无法直接打开，需先切出来）；不是压缩包返回 $null。
function Get-HiddenArchive {
    param([Parameter(Mandatory)][string]$Path, [switch]$ScanImage)

    $fs = $null
    try {
        $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        if ($fs.Length -lt 22) { return $null }
        $head = Read-StreamBytes -Stream $fs -Position 0 -Count 16

        # 1) 开头就是压缩包：正常压缩包，或只改了后缀
        $kind = Get-ArchiveMagic $head
        if ($kind) { return [pscustomobject]@{ Kind = $kind; Offset = [long]0; Length = $fs.Length; How = '文件头'; NeedCarve = $false } }

        # 2) mp4：逐个走顶层原子，看 free 原子里（zarchiver 模式）或最后一个原子之后（直接拼接）有没有压缩包
        if ($head.Length -ge 12 -and $Latin1.GetString($head, 4, 4) -ceq 'ftyp') {
            $pos = [long]0
            while ($pos + 8 -le $fs.Length) {
                $a = Read-StreamBytes -Stream $fs -Position $pos -Count 24
                $size = ConvertFrom-BigEndian $a 0 4; $hdr = 8
                if ($size -eq 1 -and $a.Length -ge 16) { $size = ConvertFrom-BigEndian $a 8 8; $hdr = 16 }
                elseif ($size -eq 0) { $size = $fs.Length - $pos }
                $type = $Latin1.GetString($a, 4, 4)
                if ($size -lt $hdr -or $pos + $size -gt $fs.Length -or $type -cnotmatch '^[\x20-\x7e\xa9]{4}$') { break }
                if ($type -ceq 'free' -or $type -ceq 'skip') {
                    $kind = Get-ArchiveMagic $a $hdr
                    # 正好在文件末尾时 zip 的尾部目录也在末尾，WinRAR 能直接打开，不必切
                    if ($kind) {
                        $atEnd = ($pos + $size -eq $fs.Length) -and $kind -eq 'zip'
                        return [pscustomobject]@{ Kind = $kind; Offset = $pos + $hdr; Length = $size - $hdr; How = 'mp4 free 原子'; NeedCarve = (-not $atEnd) }
                    }
                }
                $pos += $size
            }
            if ($pos + 8 -lt $fs.Length) {
                $kind = Get-ArchiveMagic (Read-StreamBytes -Stream $fs -Position $pos -Count 8)
                if ($kind) { return [pscustomobject]@{ Kind = $kind; Offset = $pos; Length = $fs.Length - $pos; How = 'mp4 末尾'; NeedCarve = ($kind -ne 'zip') } }
            }
        }

        # 3) mkv 附件
        if ((ConvertFrom-BigEndian $head 0 4) -eq 0x1A45DFA3) {
            $hit = Find-MkvAttachment -Stream $fs
            if ($hit) { return $hit }
        }

        # 4) 末尾有 zip 尾部目录（EOCD），且它指向的中央目录确实存在——双重校验，避免偶然出现的 4 字节误判
        $n = [int][Math]::Min($fs.Length, 65557)
        $tailPos = $fs.Length - $n
        $tail = Read-StreamBytes -Stream $fs -Position $tailPos -Count $n
        $text = $Latin1.GetString($tail)
        $eocd = "PK" + [char]5 + [char]6; $loc64 = "PK" + [char]6 + [char]7; $cdSig = "PK" + [char]1 + [char]2
        $i = $text.Length
        while ($i -gt 0) {
            $i = $text.LastIndexOf($eocd, $i - 1, [System.StringComparison]::Ordinal)
            if ($i -lt 0) { break }
            if ($i + 22 -gt $n) { continue }
            $cdSize = [long][BitConverter]::ToUInt32($tail, $i + 12)
            $cdOffset = [long][BitConverter]::ToUInt32($tail, $i + 16)
            if ($i -ge 20 -and $text.Substring($i - 20, 4) -ceq $loc64) {
                return [pscustomobject]@{ Kind = 'zip'; Offset = [long]-1; Length = [long]-1; How = '末尾 zip64'; NeedCarve = $false }
            }
            $cdPos = $tailPos + $i - $cdSize
            if ($cdSize -ge 46 -and $cdPos -ge 0 -and $cdPos - $cdOffset -ge 0 -and
                $Latin1.GetString((Read-StreamBytes -Stream $fs -Position $cdPos -Count 4)) -ceq $cdSig) {
                $start = $cdPos - $cdOffset
                return [pscustomobject]@{ Kind = 'zip'; Offset = $start; Length = $fs.Length - $start; How = '末尾 zip'; NeedCarve = $false }
            }
        }

        # 5) 图片后面拼接 rar / 7z：尾部没有可查的标记，只能在前 16MB 里找签名
        if ($ScanImage) {
            $text = $Latin1.GetString((Read-StreamBytes -Stream $fs -Position 0 -Count (16MB)))
            foreach ($pair in @(@('rar', $SigRar), @('7z', $Sig7z))) {
                $at = $text.IndexOf($pair[1], [System.StringComparison]::Ordinal)
                if ($at -gt 0) { return [pscustomobject]@{ Kind = $pair[0]; Offset = [long]$at; Length = $fs.Length - $at; How = '图片末尾'; NeedCarve = $true } }
            }
        }
        return $null
    } catch {
        Write-Host "[WARN] 无法读取，按普通文件处理: $(Split-Path -Leaf $Path) - $($_.Exception.Message)" -ForegroundColor Yellow
        return $null
    } finally {
        if ($null -ne $fs) { $fs.Dispose() }
    }
}

# 分卷组成员的文件名模式；单文件压缩包返回 $null。
function Get-ArchiveGroupPattern {
    param([Parameter(Mandatory)][pscustomobject]$Entry)
    $base = [regex]::Escape($Entry.Base)
    switch -Regex ($Entry.Type) {
        '^(zip-z|zip-z01)$' { return "^$base\.(z\d+|zip)$" }
        '^(zip|7z)-001$'    { return "^$base\.$(($Entry.Type -split '-')[0])\.\d+$" }
        '^rar-part$'        { return "^$base\.part\d+\.rar$" }
        '^rar-r00$'         { return "^$base\.(r\d\d|rar)$" }
    }
    return $null
}

# 把一批文件分成四类：Archives（可解的压缩包 / 分卷组）、Others（普通文件）、Orphans（缺首卷的分卷）、
# HasProgram（含程序文件）。StopOnProgram：发现程序文件就不再逐个识别内容（最终内容可能有上万个文件）。
function Get-LayerInfo {
    param([Parameter(Mandatory)][string]$RootDir, [string[]]$ExcludeDirs = @(), [switch]$StopOnProgram)

    $files = @(Get-FilesWithPrunedDirs -RootDir $RootDir -ExcludeDirs $ExcludeDirs)
    $info = [pscustomobject]@{
        Archives = New-Object 'System.Collections.Generic.List[object]'; ArchiveBytes = [long]0
        Others   = New-Object 'System.Collections.Generic.List[object]'; OtherBytes   = [long]0
        Orphans  = New-Object 'System.Collections.Generic.List[object]'
        HasProgram = @($files | Where-Object { $ProgramExt -contains $_.Extension }).Count -gt 0
    }
    if ($StopOnProgram -and $info.HasProgram) { return $info }

    # 标准命名的分卷按组处理：整组只算一个入口
    $grouped = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @(Get-ArchiveEntrypoints -RootDir $RootDir -ExcludeDirs $ExcludeDirs)) {
        $pattern = Get-ArchiveGroupPattern -Entry $entry
        if (-not $pattern) { continue }
        foreach ($f in $files) {
            if ($f.DirectoryName -ieq $entry.Dir -and $f.Name -match $pattern -and $grouped.Add($f.FullName)) { $info.ArchiveBytes += $f.Length }
        }
        $info.Archives.Add([pscustomobject]@{ Entry = $entry; Hidden = $null })
    }

    # 图片数量多时（漫画、图集）不逐张扫描签名，避免把整批图片读一遍
    $scanImages = @($files | Where-Object { $ImageExt -contains $_.Extension }).Count -le 50
    foreach ($f in $files) {
        if ($grouped.Contains($f.FullName)) { continue }
        if ($f.Name -match '\.(z\d{2,}|(zip|7z)\.\d{3}|part\d+\.rar|r\d\d)$') { $info.Orphans.Add($f); continue }

        $hidden = $null
        if ($NeverUnpackExt -notcontains $f.Extension -and $ProgramExt -notcontains $f.Extension) {
            $hidden = Get-HiddenArchive -Path $f.FullName -ScanImage:($scanImages -and $ImageExt -contains $f.Extension)
            # 后缀是压缩包但内容认不出（多半已损坏）：仍按压缩包去解，失败才能保住源文件
            if (-not $hidden -and @('.zip', '.7z', '.rar') -contains $f.Extension) {
                $hidden = [pscustomobject]@{ Kind = $f.Extension.TrimStart('.').ToLowerInvariant(); Offset = [long]0; Length = $f.Length; How = '后缀'; NeedCarve = $false }
            }
        }
        if ($hidden) {
            $entry = [pscustomobject]@{ Path = $f.FullName; Type = $hidden.Kind; Dir = $f.DirectoryName; Base = ($f.BaseName -replace '(?<=.)\.(zip|7z|rar)$', '') }
            $info.Archives.Add([pscustomobject]@{ Entry = $entry; Hidden = $hidden })
            $info.ArchiveBytes += $f.Length
        } else {
            $info.Others.Add($f)
            $info.OtherBytes += $f.Length
        }
    }

    # 按目录里的顺序排列（上面是先分卷组、后单文件）
    if ($info.Archives.Count -gt 1) {
        $order = New-Object 'System.Collections.Generic.Dictionary[string,int]' ([System.StringComparer]::OrdinalIgnoreCase)
        for ($i = 0; $i -lt $files.Count; $i++) { $order[$files[$i].FullName] = $i }
        $sorted = @($info.Archives | Sort-Object { $order[$_.Entry.Path] })
        $info.Archives.Clear()
        foreach ($a in $sorted) { $info.Archives.Add($a) }
    }
    return $info
}

# 这一层是否只是"包装"（应继续往下解）：有压缩包、没有程序文件，且其余文件占比不到一成
# （或总共不足 1MB，即说明文字、网址快捷方式之类）。
# Known：还没到该来源固有的层数，已知里面就是压缩包，见到就解；唯一例外是含程序文件且压缩包不到一半，
# 说明这次少包了一层，眼前的已经是软件/游戏本体。
function Test-WrapperLayer {
    param([Parameter(Mandatory)][pscustomobject]$Info, [switch]$Known)
    if ($Info.Archives.Count -eq 0) { return $false }
    if ($Known) { return -not $Info.HasProgram -or $Info.ArchiveBytes -ge $Info.OtherBytes }
    if ($Info.HasProgram) { return $false }
    return ($Info.OtherBytes -le 1MB) -or ($Info.OtherBytes -le 0.1 * ($Info.ArchiveBytes + $Info.OtherBytes))
}

# 找出工作目录里的全部来源压缩包。
# SkipProgramDirs：子文件夹里直接放着程序文件的，视为已经解好的软件/游戏，不拆其中的普通压缩包（工作目录本身不受此限）；
# 伪装成视频/图片的仍照常处理。ReportVideo：没藏压缩包的 .mp4 逐个提示。
function Get-SourceArchives {
    param([string[]]$ExcludeDirs = @(), [switch]$SkipProgramDirs, [switch]$ReportVideo)

    $scan = Get-LayerInfo -RootDir $WorkDir -ExcludeDirs $ExcludeDirs
    foreach ($f in $scan.Orphans) { Write-Host "[WARN] 分卷缺少首卷，忽略: $($f.Name)" -ForegroundColor Yellow }
    if ($ReportVideo) {
        foreach ($f in $scan.Others) { if ($f.Extension -ieq '.mp4') { Write-Host "[SKIP] $($f.Name)：里面没有发现压缩包，视为普通视频" -ForegroundColor DarkGray } }
    }

    $programDirs = @()
    if ($SkipProgramDirs -and $scan.HasProgram) {
        $rootNorm = Get-NormalizedPath $WorkDir
        $programDirs = @(Get-FilesWithPrunedDirs -RootDir $WorkDir -ExcludeDirs $ExcludeDirs | Where-Object { $ProgramExt -contains $_.Extension } |
            ForEach-Object { Get-NormalizedPath $_.DirectoryName } | Where-Object { $_ -ine $rootNorm } | Sort-Object -Unique)
    }
    foreach ($archive in $scan.Archives) {
        $ext = [System.IO.Path]::GetExtension($archive.Entry.Path)
        $disguised = $ext -ieq '.mp4' -or $ext -ieq '.mkv' -or $ImageExt -contains $ext -or
            ($archive.Hidden -and $archive.Hidden.How -ne '文件头' -and $archive.Hidden.How -ne '后缀')
        if (-not $disguised) {
            $dirNorm = Get-NormalizedPath $archive.Entry.Dir
            $hit = $programDirs | Where-Object { $dirNorm -ieq $_ -or $dirNorm.StartsWith($_ + '\', [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
            if ($hit) {
                Write-Host "[SKIP] $(Split-Path -Leaf $archive.Entry.Path)：所在文件夹含程序文件，视为现成内容（要解它请移到工作目录下）" -ForegroundColor DarkGray
                continue
            }
        }
        $archive
    }
}

function Get-ArchiveLabel {
    param([Parameter(Mandatory)][pscustomobject]$Archive)
    if ($Archive.Hidden) { return "$($Archive.Hidden.Kind)，$($Archive.Hidden.How)" }
    return Get-EntryLabel -Entry $Archive.Entry
}

# ==================== 解压链 ====================
# 一个源文件（或分卷组）一条链。分卷被分别包进多个源时，相关的链会合并，MergedInto 指向宿主链。
# Root：中间目录的上级，链目录在其下新建；Dir：直接使用已有目录（续跑）。
# KnownDepth：该来源固有的层数（0 = 未知）；Passwords：只试这些密码（$null = 用全局密码表）。
function New-Chain {
    param(
        [Parameter(Mandatory)][string]$Base, [string]$Root, [string]$Dir, [pscustomobject]$Archive,
        [string[]]$Passwords, [int]$KnownDepth = 0, [string[]]$JunkFiles = @()
    )
    if (-not $Dir) {
        $Dir = Get-UniqueDirectoryPath -DirectoryPath (Join-Path $Root (Get-SafeFolderName -Name $Base))
        New-DirectoryIfMissing -Path $Dir
    }
    return [pscustomobject]@{
        Name = (Split-Path -Leaf $Dir); Base = $Base; Dirs = @($Dir); Seq = 0; Leafs = 0; MergedInto = $null
        Sources = @(if ($Archive) { [pscustomobject]@{ Entry = $Archive.Entry; OriginalName = $null } }); Failures = @()
        Passwords = $(if ($PSBoundParameters.ContainsKey('Passwords')) { , $Passwords }); KnownDepth = $KnownDepth; JunkFiles = $JunkFiles
        FinalDir = $null
    }
}

function Resolve-Chain {
    param([Parameter(Mandatory)][pscustomobject]$Chain)
    while ($null -ne $Chain.MergedInto) { $Chain = $Chain.MergedInto }
    return $Chain
}

function Join-Chain {
    param([Parameter(Mandatory)][pscustomobject]$HostChain, [Parameter(Mandatory)][pscustomobject]$Other)
    $h = Resolve-Chain $HostChain; $o = Resolve-Chain $Other
    if ([object]::ReferenceEquals($h, $o)) { return }
    $h.Dirs += $o.Dirs; $h.Sources += $o.Sources; $h.Failures += $o.Failures; $h.Leafs += $o.Leafs
    $o.MergedInto = $h
}

function New-ChainSubDir {
    param([Parameter(Mandatory)][pscustomobject]$Chain)
    $Chain.Seq++
    $dir = Get-UniqueDirectoryPath -DirectoryPath (Join-Path $Chain.Dirs[0] ([string]$Chain.Seq))
    New-DirectoryIfMissing -Path $dir
    return $dir
}

function New-WorkItem {
    param([Parameter(Mandatory)][pscustomobject]$Chain, [Parameter(Mandatory)][pscustomobject]$Archive, [int]$Depth = 1, [pscustomobject]$Layer, [bool]$Multi)
    # Layer：所在的那一层；Multi：固有层数之外的某一层有多个压缩包，落位时要分开放
    return [pscustomobject]@{
        Chain = $Chain; Depth = $Depth; Entry = $Archive.Entry; Hidden = $Archive.Hidden; Layer = $Layer; Multi = $Multi
        ExtractEntry = $null; CarvedPath = $null; OutDir = $null; OriginalName = $null; ExitCode = $null
        Tried = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        Error = $null; NeedPassword = $false
    }
}

# 让 WinRAR 能打开：需要切的切出来（写到链目录，不动原文件），藏在末尾的 zip 改成 .zip 后缀（源文件失败时会恢复原名）。
function Initialize-WorkItem {
    param([Parameter(Mandatory)][pscustomobject]$Item)

    if ($null -ne $Item.ExtractEntry) { return }
    $entry = $Item.Entry; $hidden = $Item.Hidden
    if ($hidden -and $hidden.NeedCarve) {
        $chain = Resolve-Chain $Item.Chain
        $cut = Join-Path (New-ChainSubDir $chain) ($entry.Base + "." + $hidden.Kind)
        Write-Host "[CARVE] $(Split-Path -Leaf $entry.Path)（$($hidden.How)）-> 切出 $($hidden.Kind)，$('{0:N1}' -f ($hidden.Length / 1MB)) MB" -ForegroundColor Cyan
        $Item.CarvedPath = $cut
        $in = $null; $out = $null
        try {
            $in = [System.IO.File]::OpenRead($entry.Path)
            $out = [System.IO.File]::Create($cut)
            $in.Position = $hidden.Offset
            $buf = New-Object byte[] (4MB)
            $left = [long]$hidden.Length
            while ($left -gt 0) {
                $k = $in.Read($buf, 0, [int][Math]::Min([long]$buf.Length, $left))
                if ($k -le 0) { break }
                $out.Write($buf, 0, $k)
                $left -= $k
            }
        } finally {
            if ($null -ne $out) { $out.Dispose() }
            if ($null -ne $in) { $in.Dispose() }
        }
        $Item.ExtractEntry = [pscustomobject]@{ Path = $cut; Type = $hidden.Kind; Dir = (Split-Path -Parent $cut); Base = $entry.Base }
        return
    }

    if ($hidden -and $hidden.How -ne '文件头' -and [System.IO.Path]::GetExtension($entry.Path) -ine ".$($hidden.Kind)") {
        $oldName = Split-Path -Leaf $entry.Path
        $newPath = Get-UniqueFilePath -FilePath (Join-Path $entry.Dir ($entry.Base + ".zip"))
        Rename-Item -LiteralPath $entry.Path -NewName (Split-Path -Leaf $newPath) -ErrorAction Stop
        $entry.Path = $newPath
        $Item.OriginalName = $oldName
        if ($Item.Depth -eq 1) {
            foreach ($s in $Item.Chain.Sources) { if ([object]::ReferenceEquals($s.Entry, $entry)) { $s.OriginalName = $oldName } }
        }
        Write-Host "[RENAME] $oldName -> $(Split-Path -Leaf $newPath)（$($hidden.How)）" -ForegroundColor Green
    }
    $Item.ExtractEntry = $entry
}

# ==================== 密码 ====================
$script:PasswordOrder = New-Object 'System.Collections.Generic.List[string]'
function Add-PasswordCandidate {
    param([string[]]$Values, [switch]$First)
    foreach ($v in $Values) {
        if ([string]::IsNullOrWhiteSpace($v)) { continue }
        if ($First) { [void]$script:PasswordOrder.Remove($v); $script:PasswordOrder.Insert(0, $v) }
        elseif (-not $script:PasswordOrder.Contains($v)) { $script:PasswordOrder.Add($v) }
    }
}

# 对一批压缩包逐轮试密码：每轮各取一个没试过的密码并行解压，失败的进入下一轮。
# 使用全局密码表时，成功过的密码提到最前，同一批资源通常第二个起就一次命中。结果写回 OutDir / Error / NeedPassword。
function Invoke-PasswordTrial {
    param([object[]]$Items = @())

    # 这些退出码与密码无关：5 写盘失败（多为空间不足）、6 打不开（多为缺分卷）、8 内存不足、9 无法创建文件、255 用户中止
    $fatal = @{ 5 = '写入失败（磁盘空间不足？）'; 6 = '无法打开（缺少分卷或文件被占用）'; 8 = '内存不足'; 9 = '无法创建文件（磁盘空间不足或无权限？）'; 255 = '用户中止' }
    $pending = @($Items)
    $round = 0
    while ($pending.Count -gt 0) {
        $round++
        $tasks = @()
        foreach ($item in $pending) {
            $chain = Resolve-Chain $item.Chain
            $candidates = if ($null -ne $chain.Passwords) { $chain.Passwords } else { $script:PasswordOrder }
            $pw = $candidates | Where-Object { -not $item.Tried.Contains($_) } | Select-Object -First 1
            if ($null -eq $pw) {
                $item.NeedPassword = $true
                $item.Error = "$(if ($item.Tried.Count -gt 1) { '所有密码都' })解不开（密码不对，或文件已损坏）"
                continue
            }
            [void]$item.Tried.Add($pw)
            $tasks += [pscustomobject]@{ Entry = $item.ExtractEntry; TargetDir = (New-ChainSubDir $chain); ArchiveKey = $pw; Item = $item }
        }

        $retry = @()
        # 第一轮照常显示 [EXTRACT]，其余提示（逐个密码的失败信息、后续各轮）不刷屏；进度条不受影响
        $results = @(Invoke-ExtractionBatch -Tasks $tasks -ThrottleLimit $Parallel 6>&1 | ForEach-Object {
            if ($_ -isnot [System.Management.Automation.InformationRecord]) { $_ }
            elseif ($round -eq 1 -and "$_".StartsWith('[EXTRACT]', [System.StringComparison]::Ordinal)) { Write-Host "$_" -ForegroundColor Yellow }
        })
        foreach ($r in $results) {
            $item = $r.Task.Item
            if ($r.Success) {
                $item.OutDir = $r.Task.TargetDir
                if ($null -eq (Resolve-Chain $item.Chain).Passwords) { Add-PasswordCandidate -Values $r.Task.ArchiveKey -First }
                $note = if ($item.Tried.Count -gt 1) { "（第 $($item.Tried.Count) 个密码: $($r.Task.ArchiveKey)）" } else { "" }
                Write-Host "  [OK] $(Split-Path -Leaf $item.Entry.Path)$note" -ForegroundColor Green
                continue
            }
            Remove-Item -LiteralPath $r.Task.TargetDir -Recurse -Force -ErrorAction SilentlyContinue
            $item.ExitCode = $r.ExitCode
            if ($null -ne $r.ExitCode -and $fatal.ContainsKey([int]$r.ExitCode)) { $item.Error = $fatal[[int]$r.ExitCode] }
            else { $retry += $item }
        }
        $pending = $retry
    }
}

# ==================== 循环主体 ====================
# 把一层的内容作为最终内容落位。各脚本自己的 Move-FinalContent 决定放到哪里。
function Add-FinalContent {
    param([Parameter(Mandatory)][pscustomobject]$Node)

    $chain = Resolve-Chain $Node.Chain
    if ($Node.Depth -lt $chain.KnownDepth) {
        Write-Host "  [NOTE] $($Node.Base): 只解了 $($Node.Depth) 层就到了最终内容（该来源通常 $($chain.KnownDepth) 层），请留意" -ForegroundColor Yellow
    }
    try {
        New-DirectoryIfMissing -Path $Output
        Write-Host "  [DONE] $($Node.Base) -> output" -ForegroundColor Green
        Move-FinalContent -Node $Node -Chain $chain
        $chain.Leafs++
    } catch {
        $chain.Failures += "$($Node.Base): 移动到 output 失败 - $($_.Exception.Message)"
        Write-Host "  [FAIL] $($Node.Base): 移动到 output 失败 - $($_.Exception.Message)" -ForegroundColor Red
    }
}

# 判断每个产物目录是继续解还是落位，返回下一层要解的压缩包。
function Resolve-LayerOutput {
    param([object[]]$Nodes = @())

    foreach ($node in $Nodes) {
        $chain = Resolve-Chain $node.Chain
        foreach ($f in @(Get-FilesWithPrunedDirs -RootDir $node.Stage0Dir | Where-Object { $chain.JunkFiles -contains $_.Name })) {
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
            Write-Host "  [DELETE] 广告文件: $($f.Name)" -ForegroundColor DarkGray
        }

        $known = $node.Depth -lt $chain.KnownDepth
        # 已达到固有层数：再往下是"能解就多解"，遇到缺卷、超限等情况就原样保留，不算失败
        $extra = $chain.KnownDepth -gt 0 -and -not $known
        $info = Get-LayerInfo -RootDir $node.Stage0Dir -StopOnProgram:(-not $known)
        if ($info.Orphans.Count -gt 0 -and -not $extra) {
            $chain.Failures += "$($node.Base): 分卷不全，缺少首卷（$($info.Orphans[0].Name) 等 $($info.Orphans.Count) 个）"
            Write-Host "  [FAIL] $($node.Base): 分卷不全，缺少首卷" -ForegroundColor Red
            continue
        }
        if ($info.Orphans.Count -eq 0 -and (Test-WrapperLayer -Info $info -Known:$known)) {
            if ($node.Depth -lt $MaxDepth) {
                $node | Add-Member -NotePropertyName ItemCount -NotePropertyValue $info.Archives.Count -Force
                $multi = $node.Multi -or ($extra -and $info.Archives.Count -gt 1)
                foreach ($archive in $info.Archives) { New-WorkItem -Chain $chain -Archive $archive -Depth ($node.Depth + 1) -Layer $node -Multi $multi }
                continue
            }
            if (-not $extra) {
                $chain.Failures += "$($node.Base): 已解 $($node.Depth) 层仍是压缩包，达到上限（可用 -MaxDepth 调大）"
                Write-Host "  [FAIL] $($node.Base): 达到 $MaxDepth 层上限" -ForegroundColor Red
                continue
            }
        }

        # 含程序文件时可能没有逐个识别内容，按后缀数一下即可
        $inside = $info.Archives.Count
        if ($info.HasProgram) { $inside = @(Get-FilesWithPrunedDirs -RootDir $node.Stage0Dir | Where-Object { $_.Name -match '\.(zip|7z|rar|(zip|7z)\.001)$' }).Count }
        if ($inside -gt 0) {
            $why = if ($info.HasProgram) { '这一层含程序文件' } elseif ($node.Depth -ge $MaxDepth) { '已到层数上限' } elseif ($info.Orphans.Count -gt 0) { '分卷不全' } else { '这一层还有其他内容' }
            Write-Host "  [KEEP] $($node.Base): 里面还有 $inside 个压缩包，但$why，视为最终内容，不再往下拆" -ForegroundColor Yellow
        }
        Add-FinalContent $node
    }
}

# 处理一层：解开这批压缩包 -> 分卷跨链重组 -> 判断每个产物是继续解还是落位。返回下一层要解的压缩包。
$script:Blocked = @()
function Invoke-Layer {
    param([object[]]$Items = @())

    $ready = @()
    foreach ($item in $Items) {
        try { Initialize-WorkItem $item; $ready += $item }
        catch {
            $chain = Resolve-Chain $item.Chain
            $chain.Failures += "$(Split-Path -Leaf $item.Entry.Path): 准备失败 - $($_.Exception.Message)"
            Write-Host "  [FAIL] $(Split-Path -Leaf $item.Entry.Path): $($_.Exception.Message)" -ForegroundColor Red
        }
    }
    Invoke-PasswordTrial -Items $ready

    $nodes = @()
    $locked = @()
    foreach ($item in $ready) {
        $chain = Resolve-Chain $item.Chain
        $leaf = Split-Path -Leaf $item.Entry.Path
        if (-not $item.Error) {
            if ($item.CarvedPath) { Remove-Item -LiteralPath $item.CarvedPath -Force -ErrorAction SilentlyContinue }
            # 中间压缩包已解开就删掉省空间；源文件（第 1 层）要等整条链成功
            if ($item.Depth -gt 1) { [void](Remove-ArchiveGroup -Entry $item.Entry) }
            # CleanupEntries 里放链对象本身：重组合并后据此得知哪些链并到了一起
            $nodes += [pscustomobject]@{ Name = $chain.Name; Stage0Dir = $item.OutDir; CleanupEntries = @($chain); Chain = $chain; Depth = $item.Depth; Base = $item.Entry.Base; Multi = $item.Multi }
            continue
        }
        if ($chain.KnownDepth -gt 0 -and $item.Depth -gt $chain.KnownDepth -and ($item.NeedPassword -or $item.ExitCode -eq 6)) { $locked += $item; continue }
        Write-Host "  [FAIL] ${leaf}: $($item.Error)" -ForegroundColor Red
        if ($item.NeedPassword) { $script:Blocked += $item; continue }
        if ($item.CarvedPath) { Remove-Item -LiteralPath $item.CarvedPath -Force -ErrorAction SilentlyContinue }
        $chain.Failures += "${leaf}: $($item.Error)"
    }

    # 固有层数之外解不开的压缩包本身就是内容，原样放进 output。整层都解不开时连同目录结构一起放，否则只挑出解不开的
    foreach ($group in @($locked | Group-Object { $_.Layer.Stage0Dir })) {
        foreach ($item in $group.Group) {
            Write-Host "  [KEEP] $(Split-Path -Leaf $item.Entry.Path): $($item.Error)，原样放进 output" -ForegroundColor Yellow
            if ($item.CarvedPath) { Remove-Item -LiteralPath $item.CarvedPath -Force -ErrorAction SilentlyContinue }
            if ($item.OriginalName) {
                try {
                    Rename-Item -LiteralPath $item.Entry.Path -NewName $item.OriginalName -ErrorAction Stop
                    $item.Entry.Path = Join-Path $item.Entry.Dir $item.OriginalName
                } catch { Write-Host "  [WARN] 恢复原名失败: $($item.OriginalName)" -ForegroundColor Yellow }
            }
        }
        $layer = $group.Group[0].Layer
        if ($group.Count -eq $layer.ItemCount) { Add-FinalContent $layer; continue }
        foreach ($item in $group.Group) {
            $chain = Resolve-Chain $item.Chain
            $dir = New-ChainSubDir $chain
            $pattern = Get-ArchiveGroupPattern -Entry $item.Entry
            try {
                foreach ($f in @(Get-ChildItem -LiteralPath $item.Entry.Dir -File -Force | Where-Object { $_.FullName -ieq $item.Entry.Path -or ($pattern -and $_.Name -match $pattern) })) {
                    Move-Item -LiteralPath $f.FullName -Destination (Join-Path $dir $f.Name) -ErrorAction Stop
                }
            } catch { $chain.Failures += "$(Split-Path -Leaf $item.Entry.Path): 移动失败 - $($_.Exception.Message)"; continue }
            Add-FinalContent ([pscustomobject]@{ Stage0Dir = $dir; Chain = $chain; Depth = $layer.Depth; Base = $item.Entry.Base; Multi = $true })
        }
    }

    $nodes = @(Merge-SplitVolumeGroups -Jobs $nodes)
    foreach ($node in $nodes) { foreach ($c in $node.CleanupEntries) { Join-Chain -HostChain $node.Chain -Other $c } }
    return @(Resolve-LayerOutput -Nodes $nodes)
}

# 一层一层解到底。解不开、需要补密码的留在 $script:Blocked 里，由调用方决定重试还是放弃。
function Invoke-ExtractionLoop {
    param([object[]]$Items = @())
    while ($Items.Count -gt 0) {
        $depths = @($Items | ForEach-Object { $_.Depth } | Sort-Object -Unique) -join '/'
        Write-Host "`n第 $depths 层: $($Items.Count) 个压缩包" -ForegroundColor Yellow
        Write-Host "----------------------------------------"
        $Items = @(Invoke-Layer -Items $Items)
    }
}

function Stop-BlockedItems {
    foreach ($item in $script:Blocked) {
        $chain = Resolve-Chain $item.Chain
        $chain.Failures += "$(Split-Path -Leaf $item.Entry.Path): $($item.Error)"
        if ($item.CarvedPath) { Remove-Item -LiteralPath $item.CarvedPath -Force -ErrorAction SilentlyContinue }
    }
    $script:Blocked = @()
}

# 续跑（仅固定来源的脚本使用）：上次留下的中间目录里还有压缩包、而源文件已经不在的，接着往下解，返回待解压缩包。
# 源文件还在的直接从源文件重新开始，旧中间目录不动，只提示一声。NewChain 由调用方按目录建链，返回 $null 表示跳过。
function Resume-Leftovers {
    param([Parameter(Mandatory)][string]$Root, [object[]]$Chains = @(), [Parameter(Mandatory)][scriptblock]$NewChain)

    if (-not (Test-Path -LiteralPath $Root)) { return }
    $sourceNames = @($Chains | ForEach-Object { Get-SafeFolderName -Name $_.Base })
    $nodes = @()
    foreach ($dir in @(Get-ChildItem -LiteralPath $Root -Directory -Force -ErrorAction SilentlyContinue)) {
        if ((Get-LayerInfo -RootDir $dir.FullName).Archives.Count -eq 0) { continue }
        if ($sourceNames -contains $dir.Name -or $sourceNames -contains ($dir.Name -replace '__\d+$', '')) {
            Write-Host "[INFO] $(Split-Path -Leaf $Root)\$($dir.Name) 是上次留下的中间文件，本次从源文件重新解；确认不需要后可手动删除" -ForegroundColor DarkGray
            continue
        }
        $chain = & $NewChain $dir
        if ($null -eq $chain) { continue }
        Write-Host "[RESUME] $(Split-Path -Leaf $Root)\$($dir.Name)" -ForegroundColor Cyan
        $nodes += [pscustomobject]@{ Name = $chain.Name; Stage0Dir = $dir.FullName; CleanupEntries = @($chain); Chain = $chain; Depth = 1; Base = $dir.Name; Multi = $false }
    }
    $nodes = @(Merge-SplitVolumeGroups -Jobs $nodes)
    foreach ($node in $nodes) { foreach ($c in $node.CleanupEntries) { Join-Chain -HostChain $node.Chain -Other $c } }
    return @(Resolve-LayerOutput -Nodes $nodes)
}

# 收尾一条链。成功：随包附带的零散文件移到 output\_附带文件\<链名>\，删除源；失败：源恢复原名，中间文件保留。
function Complete-Chain {
    param([Parameter(Mandatory)][pscustomobject]$Chain)

    $success = $Chain.Failures.Count -eq 0 -and $Chain.Leafs -gt 0
    if ($success) {
        try {
            foreach ($dir in $Chain.Dirs) {
                foreach ($f in @(Get-FilesWithPrunedDirs -RootDir $dir)) {
                    $target = Join-Path (Join-Path $Output "_附带文件") $Chain.Name
                    New-DirectoryIfMissing -Path $target
                    Move-Item -LiteralPath $f.FullName -Destination (Get-UniqueFilePath -FilePath (Join-Path $target $f.Name)) -ErrorAction Stop
                }
                Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
            }
        } catch {
            $success = $false
            $Chain.Failures += "附带文件移动失败 - $($_.Exception.Message)"
        }
    }

    if ($success -and $DeleteFlag) {
        foreach ($s in $Chain.Sources) { [void](Remove-ArchiveGroup -Entry $s.Entry) }
        $note = if ($Chain.Sources.Count -gt 0) { "已删除 $($Chain.Sources.Count) 个源" } else { '续跑完成' }
        Write-Host "[CHAIN OK] $($Chain.Name) -> $note" -ForegroundColor Green
        return $true
    }

    foreach ($s in $Chain.Sources) {
        if (-not $s.OriginalName) { continue }
        try { Rename-Item -LiteralPath $s.Entry.Path -NewName $s.OriginalName -ErrorAction Stop }
        catch { Write-Host "  [WARN] 恢复原名失败: $(Split-Path -Leaf $s.Entry.Path) -> $($s.OriginalName)" -ForegroundColor Yellow }
    }
    if ($success) {
        Write-Host "[CHAIN OK] $($Chain.Name) -> 源文件保留（KeepFiles）" -ForegroundColor Green
        return $true
    }
    if ($Chain.Failures.Count -eq 0) { $Chain.Failures += '没有得到任何最终内容' }
    Write-Host "[CHAIN FAIL] $($Chain.Name)（源文件已保留）" -ForegroundColor Red
    foreach ($m in $Chain.Failures) { Write-Host "    - $m" -ForegroundColor Red }
    return $false
}

# 收尾：逐条链定成败、删源或恢复原名，清理空目录，打印汇总。返回失败的链数。
function Complete-Run {
    param([object[]]$Chains = @(), [Parameter(Mandatory)][string]$WorkRoot, [string[]]$ProtectDirs = @(), [string]$FailHint = "")

    $ok = 0; $bad = 0
    if ($Chains.Count -gt 0) {
        Write-Host "`n收尾" -ForegroundColor Yellow
        Write-Host "----------------------------------------"
        foreach ($chain in $Chains) {
            if ($null -ne $chain.MergedInto) { continue }
            if (Complete-Chain $chain) { $ok++ } else { $bad++ }
        }
    }
    if (Test-Path -LiteralPath $WorkRoot) {
        Remove-EmptyDirs -Root $WorkRoot
        if (@(Get-ChildItem -LiteralPath $WorkRoot -Force -ErrorAction SilentlyContinue).Count -eq 0) { Remove-Item -LiteralPath $WorkRoot -Force -ErrorAction SilentlyContinue }
    }
    if ($DeleteFlag) { Remove-EmptyDirs -Root $WorkDir -ProtectDirs $ProtectDirs }

    Write-Host ""
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "全部完成: 成功 $ok，失败 $bad" -ForegroundColor Cyan
    if ($bad -gt 0) { Write-Host "失败的源文件都已保留；中间文件在 $(Split-Path -Leaf $WorkRoot)$FailHint" -ForegroundColor Yellow }
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host ""
}

# ==================== 落位 ====================
# 整条链共用一个 output\<编号名>\；上一批遗留的同名目录自动避让（F_01 -> F_01__2）。
function Move-FinalContent {
    param([Parameter(Mandatory)][pscustomobject]$Node, [Parameter(Mandatory)][pscustomobject]$Chain)

    if (-not $Chain.FinalDir) {
        $Chain.FinalDir = Get-UniqueDirectoryPath -DirectoryPath (Join-Path $Output $Chain.Base)
        New-DirectoryIfMissing -Path $Chain.FinalDir
    }
    Write-Host "         放入 output\$(Split-Path -Leaf $Chain.FinalDir)" -ForegroundColor DarkGray
    if ($Node.Multi) { Move-SmartExtractedContent -TmpDir $Node.Stage0Dir -OutputDir $Chain.FinalDir -BaseName (Get-SafeFolderName -Name $Node.Base) }
    else { Move-ExtractedContentIntoNamedDir -TmpDir $Node.Stage0Dir -TargetDir $Chain.FinalDir }
}

# ==================== 主流程 ====================
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "FLYYZ/yecgaa 手动分类融合解压脚本（WinRAR）" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

if (-not (Test-Path -LiteralPath $WinRarExe)) {
    Write-Host "错误: 未找到 WinRAR" -ForegroundColor Red
    Write-Host "路径: $WinRarExe" -ForegroundColor Red
    Read-Host "按回车键退出"
    exit 1
}
Write-Host "[OK] WinRAR: $WinRarExe" -ForegroundColor Green
if ($Parallel -gt 1) { Write-Host "并行度: $Parallel" -ForegroundColor Gray }
if (-not $DeleteFlag) { Write-Host "KeepFiles: 已启用（不删除任何源文件）" -ForegroundColor Gray }
Write-Host ""

$excludeDirs = @($Output0, (Join-Path $WorkDir "output1"), (Join-Path $WorkDir "output0_auto"), $Output)
$chains = @()
$items = @()

Write-Host "手动分类压缩包 -> F_* / Y_* 编号名" -ForegroundColor Yellow
Write-Host "----------------------------------------"
Convert-ClassifiedSources -ExcludeDirs $excludeDirs
Write-Host ""

foreach ($archive in @(Get-SourceArchives -ExcludeDirs $excludeDirs)) {
    $archiveProfile = Get-ProfileForName -BaseName $archive.Entry.Base
    if ($null -eq $archiveProfile) { continue }   # 选了跳过，或改名失败
    Write-Host "[SOURCE] $(Split-Path -Leaf $archive.Entry.Path)（$(Get-ArchiveLabel $archive)）[$($archiveProfile.Display)]" -ForegroundColor Cyan
    $chain = New-Chain -Base $archive.Entry.Base -Root (Join-Path $Output0 $archiveProfile.Key) -Archive $archive -Passwords $archiveProfile.Password -KnownDepth $archiveProfile.Depth
    $chains += $chain
    $items += New-WorkItem -Chain $chain -Archive $archive
}
if ($items.Count -eq 0) { Write-Host "没有要处理的压缩包" -ForegroundColor Gray }

foreach ($key in 'FLYYZ', 'yecgaa') {
    $items += @(Resume-Leftovers -Root (Join-Path $Output0 $key) -Chains $chains -NewChain {
        param($dir)
        $chain = New-Chain -Base $dir.Name -Dir $dir.FullName -Passwords $Profiles[$key].Password -KnownDepth $Profiles[$key].Depth
        $script:chains += $chain
        $chain
    })
}

Invoke-ExtractionLoop -Items $items
Stop-BlockedItems
Complete-Run -Chains $chains -WorkRoot $Output0 -ProtectDirs @($Output)
Read-Host "按回车键退出"
