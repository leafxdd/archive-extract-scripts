#Requires -Version 5.1
<#
.SYNOPSIS
    extract.ps1 - 统一解压脚本（合并所有来源，全 WinRAR 版）
.DESCRIPTION
    启动后显示交互式菜单，选择来源后自动执行对应的解压管线。
    支持 zip / 7z / rar / 各类分卷，自动处理 mp4 伪装。
    四种管线共用同一套 WinRAR 引擎：
      - standard    深度2：mp4 -> output0\<入口名> -> output(smart)
      - three-stage 深度3：mp4 -> output0\<入口名> -> output1\<入口名>\<包名> -> output(smart)
      - direct      深度1：直接解压到 output\<相对路径>，不还原 mp4
      - yejiang     simple(同 standard) / split-structured(保留结构) / split-flatten(平铺)；
                    第二次解压前把伪装成 .jpg 的中间压缩包（带 zip 尾部目录）还原为 .zip
    所有管线均为链级删除：只有整条解压链全部成功后，才删除该链的源文件与中间压缩包；
    失败链保留源文件与中间产物以便排查。
.NOTES
    全部解压均使用 WinRAR，不再依赖 7-Zip。
    退出码 0 但未解出任何内容（头加密 7z 遇错误密码的典型表现）一律按失败处理，避免误删。
    -Parallel N 可让最多 N 个 WinRAR 同时解压（默认 1 = 串行）；落位与删除始终串行。
    SSD 建议 2-4，机械硬盘建议保持 1（并行寻道反而更慢）。
#>

param(
    [string]$WorkDir = $PSScriptRoot,
    [switch]$KeepFiles = $false,
    [int]$Parallel = 1
)

# ==================== 初始化 ====================
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$PSDefaultParameterValues['*:Encoding'] = 'utf8'

# 规范化 WorkDir（避免相对路径/通配符导致的相对路径计算异常）
try {
    $WorkDir = (Get-Item -LiteralPath $WorkDir -ErrorAction Stop).FullName
} catch {
    Write-Host "错误: WorkDir 不存在或不可访问: $WorkDir" -ForegroundColor Red
    Read-Host "按回车键退出"
    exit 1
}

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

# 以下脚本级变量在选择来源后于主入口设置，供各管线/层级函数读取
$Password  = $null
$JunkFiles = @()
$Output0   = Join-Path $WorkDir "output0"
$Output1   = Join-Path $WorkDir "output1"
$Output    = Join-Path $WorkDir "output"

# ==================== 来源配置 ====================
$Profiles = [ordered]@{
    'yecgaa'        = @{ Password = 'yecgaa';       Pipeline = 'standard';    JunkFiles = @() }
    'FLYYZ'         = @{ Password = 'FLYYZ';        Pipeline = 'standard';    JunkFiles = @() }
    'doro'          = @{ Password = 'doro';         Pipeline = 'three-stage'; JunkFiles = @('好用的VPN和AI茶馆.txt') }
    'PADIO294'      = @{ Password = 'PADIO294';     Pipeline = 'standard';    JunkFiles = @() }
    'c291dGhwbHVz'  = @{ Password = 'c291dGhwbHVz'; Pipeline = 'direct';      JunkFiles = @() }
    'yejiang'       = @{ Password = 'yejiang';      Pipeline = 'yejiang';     JunkFiles = @() }
}

# ==================== 交互式菜单 ====================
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

# ==================== 共享引擎：基础工具 ====================
function New-DirectoryIfMissing {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { [System.IO.Directory]::CreateDirectory($Path) | Out-Null }
}

function Get-NormalizedPath {
    param([Parameter(Mandatory)][string]$Path)
    try { return ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\', '/') }
    catch { return $Path.TrimEnd('\', '/') }
}

function Test-IsUnderPath {
    param([Parameter(Mandatory)][string]$ChildPath, [Parameter(Mandatory)][string]$ParentPath)
    $child = Get-NormalizedPath $ChildPath
    $parent = Get-NormalizedPath $ParentPath
    return ($child -ieq $parent) -or ($child.StartsWith($parent + '\', [System.StringComparison]::OrdinalIgnoreCase))
}

function Test-IsUnderAnyPath {
    param([Parameter(Mandatory)][string]$ChildPath, [string[]]$ParentPaths = @())
    foreach ($parent in $ParentPaths) {
        if ($parent -and (Test-IsUnderPath -ChildPath $ChildPath -ParentPath $parent)) { return $true }
    }
    return $false
}

function Get-SafeFolderName {
    param([Parameter(Mandatory)][string]$Name)
    $safe = $Name -replace '[<>:"/\\|?*\x00-\x1F]', '_'
    $safe = $safe.Trim().TrimEnd('.', ' ')
    if ([string]::IsNullOrWhiteSpace($safe)) { return "archive" }
    return $safe
}

function Get-RelativeDirectory {
    param([Parameter(Mandatory)][string]$RootDir, [Parameter(Mandatory)][string]$ChildDir)
    $root = Get-NormalizedPath $RootDir
    $child = Get-NormalizedPath $ChildDir
    if ($child -ieq $root) { return "" }
    if ($child.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        return $child.Substring($root.Length + 1).Trim('\')
    }
    return ""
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

# ==================== 共享引擎：入口检测与删除 ====================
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

# ==================== 共享引擎：解压（全部使用 WinRAR）====================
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

# 解压失败的隔离临时目录：空则删除，有残留则保留供排查。
function Remove-FailedExtractionTemp {
    param([Parameter(Mandatory)][string]$TmpDir)

    if (-not (Test-Path -LiteralPath $TmpDir)) { return }
    $leftover = @(Get-ChildItem -LiteralPath $TmpDir -Force -ErrorAction SilentlyContinue)
    if ($leftover.Count -eq 0) { Remove-Item -LiteralPath $TmpDir -Force -ErrorAction SilentlyContinue }
    else { Write-Host "  [KEEP] 解压失败，保留临时目录: $(Split-Path -Leaf $TmpDir)" -ForegroundColor Yellow }
}

# 落位（串行）：把隔离临时目录的全部内容移入目标目录，条目冲突时把既有项改名让位（direct / flatten 用）。
function Move-ExtractedContentIntoDir {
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

# ==================== 共享引擎：管线层级 ====================
function Convert-Mp4ToZip {
    param([string[]]$ExcludeDirs)

    $mp4Files = @(Get-FilesWithPrunedDirs -RootDir $WorkDir -ExcludeDirs $ExcludeDirs |
        Where-Object { $_.Extension -ieq '.mp4' })

    foreach ($file in $mp4Files) {
        $desiredZipPath = Join-Path $file.DirectoryName ($file.BaseName + ".zip")
        $zipPath = Get-UniqueFilePath -FilePath $desiredZipPath
        try {
            Rename-Item -LiteralPath $file.FullName -NewName (Split-Path -Leaf $zipPath) -ErrorAction Stop
            Write-Host "[RENAME] $($file.Name) -> $(Split-Path -Leaf $zipPath)" -ForegroundColor Green
        } catch {
            Write-Host "[ERROR] MP4 重命名失败: $($file.Name) - $_" -ForegroundColor Red
        }
    }
}

# 判断文件是否带 zip 尾部目录（EOCD，签名 PK\x05\x06）：zip 直接改扩展名、图片后追加 zip 的图种都满足，
# 普通图片不满足。EOCD 必在文件末尾 22 字节 + 最长 65535 字节注释之内，只读这段尾部即可。
function Test-ZipEndRecord {
    param([Parameter(Mandatory)][string]$Path)

    $fs = $null
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        $len = [int][Math]::Min($fs.Length, 65557)
        if ($len -lt 22) { return $false }
        [void]$fs.Seek(-$len, [System.IO.SeekOrigin]::End)
        $buf = New-Object byte[] $len
        $read = 0
        while ($read -lt $len) {
            $n = $fs.Read($buf, $read, $len - $read)
            if ($n -le 0) { break }
            $read += $n
        }
        # Latin1 字节与字符一一映射，可直接用字符串检索字节签名
        $tail = [System.Text.Encoding]::GetEncoding(28591).GetString($buf, 0, $read)
        return $tail.IndexOf(('PK' + [char]5 + [char]6), [System.StringComparison]::Ordinal) -ge 0
    } catch {
        return $false
    } finally {
        if ($null -ne $fs) { $fs.Dispose() }
    }
}

# yejiang 的中间压缩包可能伪装成 .jpg：第二次解压扫描入口前，把目录树里带 zip 尾部目录的 .jpg
# 还原为 .zip，随后按普通入口解压（成功随链清理删除，失败随链保留）。
# 真正的图片保持原名不动——改成 .zip 必然解压失败，会拖垮整条链、源文件永远删不掉。
function Convert-JpgToZip {
    param([Parameter(Mandatory)][string]$RootDir)

    if (-not (Test-Path -LiteralPath $RootDir)) { return }
    $jpgFiles = @(Get-ChildItem -LiteralPath $RootDir -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -ieq '.jpg' })

    foreach ($file in $jpgFiles) {
        if (-not (Test-ZipEndRecord -Path $file.FullName)) {
            Write-Host "[SKIP] 非压缩包图片，保留原名: $($file.Name)" -ForegroundColor DarkGray
            continue
        }
        $zipPath = Get-UniqueFilePath -FilePath (Join-Path $file.DirectoryName ($file.BaseName + ".zip"))
        try {
            Rename-Item -LiteralPath $file.FullName -NewName (Split-Path -Leaf $zipPath) -ErrorAction Stop
            Write-Host "[RENAME] $($file.Name) -> $(Split-Path -Leaf $zipPath)" -ForegroundColor Green
        } catch {
            Write-Host "[ERROR] JPG 重命名失败: $($file.Name) - $_" -ForegroundColor Red
        }
    }
}

# 收集 stage0 任务：为每个初始入口预创建唯一隔离目录 output0\<入口名>（串行预分配，避免并发竞态）
function Get-InitialStageTasks {
    param(
        [object[]]$Entries = @(),
        [Parameter(Mandatory)][string]$ArchiveKey
    )

    $tasks = @()
    foreach ($entry in $Entries) {
        Write-Host "[ARCHIVE] $(Split-Path -Leaf $entry.Path)" -ForegroundColor Cyan
        $targetName = Get-SafeFolderName -Name $entry.Base
        $targetDir = Get-UniqueDirectoryPath -DirectoryPath (Join-Path $Output0 $targetName)
        if ((Split-Path -Leaf $targetDir) -ne $targetName) {
            Write-Host "  [RENAME] 目标目录已存在，改用: $(Split-Path -Leaf $targetDir)" -ForegroundColor Yellow
        }
        New-DirectoryIfMissing -Path $targetDir
        $tasks += [pscustomobject]@{ Entry = $entry; TargetDir = $targetDir; ArchiveKey = $ArchiveKey; Name = $targetName }
    }
    return @($tasks)
}

# 收集中间层任务：每个入口解到 TargetRoot\<相对路径>\<压缩包名>\（隔离目录，串行预分配）
function Get-IntermediateLayerTasks {
    param(
        [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][string]$TargetRoot,
        [Parameter(Mandatory)][string]$ArchiveKey
    )

    $entries = @(Get-ArchiveEntrypoints -RootDir $SourceDir)
    if ($entries.Count -eq 0) { return @() }

    $tasks = @()
    foreach ($entry in $entries) {
        $relDir = Get-RelativeDirectory -RootDir $SourceDir -ChildDir $entry.Dir
        $archiveFolder = Get-SafeFolderName -Name $entry.Base
        $desired = if ($relDir) { Join-Path (Join-Path $TargetRoot $relDir) $archiveFolder } else { Join-Path $TargetRoot $archiveFolder }
        $targetDir = Get-UniqueDirectoryPath -DirectoryPath $desired
        if ($targetDir -ne $desired) {
            Write-Host "  [RENAME] 目标目录已存在，改用: $(Split-Path -Leaf $targetDir)" -ForegroundColor Yellow
        }
        New-DirectoryIfMissing -Path $targetDir
        $tasks += [pscustomobject]@{ Entry = $entry; TargetDir = $targetDir; ArchiveKey = $ArchiveKey }
    }
    return @($tasks)
}

# 收集一个源目录的最终层任务：每个内层入口对应一个预创建的隔离临时目录 output\.__unpack_<名>
function Get-FinalLayerTasks {
    param(
        [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][string]$ArchiveKey
    )

    $entries = @(Get-ArchiveEntrypoints -RootDir $SourceDir)
    if ($entries.Count -eq 0) { return @() }

    New-DirectoryIfMissing -Path $Output
    $tasks = @()
    foreach ($entry in $entries) {
        $baseName = Get-SafeFolderName -Name $entry.Base
        $tmpTarget = Get-UniqueDirectoryPath -DirectoryPath (Join-Path $Output (".__unpack_" + $baseName))
        New-DirectoryIfMissing -Path $tmpTarget
        $tasks += [pscustomobject]@{ Entry = $entry; TargetDir = $tmpTarget; ArchiveKey = $ArchiveKey; BaseName = $baseName }
    }
    return @($tasks)
}

# 最终层收割：成功 smart 落位、失败清理临时目录（串行，绝不并发）
function Complete-FinalLayerResult {
    param(
        [Parameter(Mandatory)][pscustomobject]$Result,
        [Parameter(Mandatory)][string]$LayerName
    )

    $leaf = Split-Path -Leaf $Result.Task.Entry.Path
    if ($Result.Success) {
        Move-SmartExtractedContent -TmpDir $Result.Task.TargetDir -OutputDir $Output -BaseName $Result.Task.BaseName
        Write-Host "  [OK] $LayerName 完成: $leaf" -ForegroundColor Green
    } else {
        Remove-FailedExtractionTemp -TmpDir $Result.Task.TargetDir
        Write-Host "  [FAIL] $LayerName 失败: $leaf" -ForegroundColor Red
    }
}

function Get-ResumableStage0Jobs {
    param([object[]]$ExistingJobs = @())

    if (-not (Test-Path -LiteralPath $Output0)) { return @() }

    $knownStage0Dirs = @{}
    foreach ($job in @($ExistingJobs | Where-Object { $_.Success })) {
        if ($job.Stage0Dir) { $knownStage0Dirs[(Get-NormalizedPath -Path $job.Stage0Dir)] = $true }
    }

    $resumedJobs = @()
    foreach ($dir in @(Get-ChildItem -LiteralPath $Output0 -Directory -Force -ErrorAction SilentlyContinue)) {
        $dirKey = Get-NormalizedPath -Path $dir.FullName
        if ($knownStage0Dirs.ContainsKey($dirKey)) { continue }
        if (@(Get-ArchiveEntrypoints -RootDir $dir.FullName).Count -eq 0) { continue }

        Write-Host "[RESUME] output0\$($dir.Name)" -ForegroundColor Cyan
        $resumedJobs += [pscustomobject]@{
            Success   = $true
            Source    = $null
            Stage0Dir = $dir.FullName
            Name      = $dir.Name
            CleanupEntries = @()
            Resumed   = $true
        }
    }

    return @($resumedJobs)
}

function Get-ArchiveEntryCleanupKey {
    param([Parameter(Mandatory)][pscustomobject]$Entry)
    return "{0}|{1}" -f $Entry.Type, (Get-NormalizedPath -Path $Entry.Path)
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

function Invoke-CompletedChainCleanup {
    param([object[]]$Chains)

    if (-not $DeleteFlag) {
        Write-Host "跳过链路源文件清理（KeepFiles 已启用）" -ForegroundColor Gray
        return
    }

    $completedChains = @($Chains | Where-Object { $_.Success })
    if ($completedChains.Count -eq 0) {
        Write-Host "没有完整成功的链路需要清理" -ForegroundColor Gray
        return
    }

    Write-Host "`n清理完整成功的解压链..." -ForegroundColor Yellow
    Write-Host "----------------------------------------"

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $deletedCount = 0
    foreach ($chain in $completedChains) {
        $entries = @($chain.CleanupEntries | Where-Object { $null -ne $_ })
        if ($entries.Count -eq 0) { continue }
        Write-Host "[CHAIN OK] $($chain.Name) -> 清理 $($entries.Count) 个压缩包入口" -ForegroundColor Green
        foreach ($entry in $entries) {
            $key = Get-ArchiveEntryCleanupKey -Entry $entry
            if (-not $seen.Add($key)) { continue }
            $leaf = Split-Path -Leaf $entry.Path
            if (Remove-ArchiveGroup -Entry $entry) {
                Write-Host "  [DELETE] $leaf" -ForegroundColor DarkGray
                $deletedCount++
            }
        }
    }
    Write-Host "  [OK] 已清理 $deletedCount 个链路压缩包入口" -ForegroundColor Green
}

function Remove-JunkFiles {
    param([object[]]$Chains)

    if ($JunkFiles.Count -eq 0) { return }
    $hasSuccess = @($Chains | Where-Object { $_.Success }).Count -gt 0
    if (-not $hasSuccess) { return }

    Write-Host "`n清理垃圾文件..." -ForegroundColor Yellow
    $deleted = 0
    Get-ChildItem -LiteralPath $Output -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $JunkFiles -contains $_.Name } |
        ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
            Write-Host "  [DELETE] $(ConvertTo-PlainPath $_.FullName)" -ForegroundColor DarkGray
            $deleted++
        }
    if ($deleted -gt 0) { Write-Host "  [OK] 已删除 $deleted 个垃圾文件" -ForegroundColor Green }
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

function Remove-IntermediateDirsIfEmpty {
    param([string[]]$Dirs)
    foreach ($dir in $Dirs) {
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        $remainingFiles = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction SilentlyContinue)
        if ($remainingFiles.Count -eq 0) {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host "  [OK] 已删除中间目录: $(Split-Path -Leaf $dir)" -ForegroundColor Green
        } else {
            Write-Host "  [KEEP] $(Split-Path -Leaf $dir) 仍有文件，保留以供排查" -ForegroundColor Yellow
        }
    }
}

# ==================== 管线编排 ====================
# 深度2：mp4 -> output0\<入口名> -> output(smart)，链级删除
function Invoke-StandardPipeline {
    param([switch]$JpgToZip)

    foreach ($dir in @($Output0, $Output)) { New-DirectoryIfMissing -Path $dir }
    $excludeDirs = @($Output0, $Output)

    Write-Host "步骤 0: 还原 .mp4 -> .zip" -ForegroundColor Yellow
    Write-Host "----------------------------------------"
    Convert-Mp4ToZip -ExcludeDirs $excludeDirs

    Write-Host "`n步骤 1: 初始入口 -> output0\<入口名>" -ForegroundColor Yellow
    Write-Host "----------------------------------------"
    $initialEntries = @(Get-ArchiveEntrypoints -RootDir $WorkDir -ExcludeDirs $excludeDirs)
    $jobs = @()
    if ($initialEntries.Count -eq 0) {
        Write-Host "未发现可处理的初始压缩包" -ForegroundColor Gray
    } else {
        $stage0Tasks = @(Get-InitialStageTasks -Entries $initialEntries -ArchiveKey $Password)
        foreach ($r in @(Invoke-ExtractionBatch -Tasks $stage0Tasks -ThrottleLimit $Parallel)) {
            $leaf = Split-Path -Leaf $r.Task.Entry.Path
            if ($r.Success) { Write-Host "  [OK] 第一层完成: $leaf" -ForegroundColor Green }
            else { Write-Host "  [FAIL] 第一层失败: $leaf" -ForegroundColor Red }
            $jobs += [pscustomobject]@{
                Success   = $r.Success
                Source    = $r.Task.Entry
                Stage0Dir = $r.Task.TargetDir
                Name      = $r.Task.Name
                CleanupEntries = if ($r.Success) { @($r.Task.Entry) } else { @() }
            }
        }
        Write-Host ""
    }

    # yejiang：中间包伪装成 .jpg 的先还原为 .zip；放在恢复扫描之前，只剩 .jpg 的旧 output0 目录也能续跑
    if ($JpgToZip) { Convert-JpgToZip -RootDir $Output0 }

    $successfulJobs = @($jobs | Where-Object { $_.Success })
    $resumedJobs = @(Get-ResumableStage0Jobs -ExistingJobs $successfulJobs)
    if ($resumedJobs.Count -gt 0) {
        Write-Host "`n恢复已有 output0 中间任务: $($resumedJobs.Count) 个" -ForegroundColor Yellow
        $successfulJobs = @($successfulJobs + $resumedJobs)
    }

    # 内层分卷被拆装进多个外层源时，把分散在各 stage0 目录的同组分卷聚齐并合并链（详见函数注释）
    $successfulJobs = @(Merge-SplitVolumeGroups -Jobs $successfulJobs)

    Write-Host "`n步骤 2: output0 -> output (smart)" -ForegroundColor Yellow
    Write-Host "----------------------------------------"
    $chainResults = @()
    $allFinalTasks = @()
    foreach ($job in $successfulJobs) {
        $chain = [pscustomobject]@{
            Name           = $job.Name
            Job            = $job
            Success        = $false
            HasFinalTasks  = $false
            FailedCount    = 0
            FailedStage    = ""
            CleanupEntries = @($job.CleanupEntries | Where-Object { $null -ne $_ })
        }
        Write-Host "[$($job.Name)] output0\$($job.Name) -> output (smart)" -ForegroundColor Cyan
        $finalTasks = @(Get-FinalLayerTasks -SourceDir $job.Stage0Dir -ArchiveKey $Password)
        if ($finalTasks.Count -eq 0) {
            Write-Host "[最终层] 未发现可解压的压缩包" -ForegroundColor Gray
        } else {
            $chain.HasFinalTasks = $true
            foreach ($t in $finalTasks) { $t | Add-Member -NotePropertyName Chain -NotePropertyValue $chain }
            $allFinalTasks += $finalTasks
        }
        $chainResults += $chain
    }

    foreach ($r in @(Invoke-ExtractionBatch -Tasks $allFinalTasks -ThrottleLimit $Parallel)) {
        Complete-FinalLayerResult -Result $r -LayerName "最终层"
        $chain = $r.Task.Chain
        $chain.CleanupEntries = @($chain.CleanupEntries + $r.Task.Entry)
        if (-not $r.Success) { $chain.FailedCount++ }
    }

    Write-Host ""
    foreach ($chain in $chainResults) {
        $chain.Success = $chain.HasFinalTasks -and ($chain.FailedCount -eq 0)
        if (-not $chain.Success) { $chain.FailedStage = "最终层" }
        if ($chain.Success) { Write-Host "[CHAIN OK] $($chain.Name)" -ForegroundColor Green }
        else { Write-Host "[CHAIN FAIL] $($chain.Name): $($chain.FailedStage)" -ForegroundColor Red }
    }
    Write-Host ""

    Invoke-CompletedChainCleanup -Chains $chainResults
    Remove-JunkFiles -Chains $chainResults
    if ($DeleteFlag) {
        Write-Host "`n清点空文件夹..." -ForegroundColor Yellow
        Write-Host "----------------------------------------"
        Remove-IntermediateDirsIfEmpty -Dirs @($Output0)
        Remove-EmptyDirs -Root $WorkDir -ProtectDirs @($Output)
    }
}

# 深度3：mp4 -> output0\<入口名> -> output1\<入口名>\<包名> -> output(smart)，链级删除，中间层失败则跳过最终层
function Invoke-ThreeStagePipeline {
    foreach ($dir in @($Output0, $Output1, $Output)) { New-DirectoryIfMissing -Path $dir }
    $excludeDirs = @($Output0, $Output1, $Output)

    Write-Host "步骤 0: 还原 .mp4 -> .zip" -ForegroundColor Yellow
    Write-Host "----------------------------------------"
    Convert-Mp4ToZip -ExcludeDirs $excludeDirs

    Write-Host "`n步骤 1: 初始入口 -> output0\<入口名>" -ForegroundColor Yellow
    Write-Host "----------------------------------------"
    $initialEntries = @(Get-ArchiveEntrypoints -RootDir $WorkDir -ExcludeDirs $excludeDirs)
    $jobs = @()
    if ($initialEntries.Count -eq 0) {
        Write-Host "未发现可处理的初始压缩包" -ForegroundColor Gray
    } else {
        $stage0Tasks = @(Get-InitialStageTasks -Entries $initialEntries -ArchiveKey $Password)
        foreach ($r in @(Invoke-ExtractionBatch -Tasks $stage0Tasks -ThrottleLimit $Parallel)) {
            $leaf = Split-Path -Leaf $r.Task.Entry.Path
            if ($r.Success) { Write-Host "  [OK] 第一层完成: $leaf" -ForegroundColor Green }
            else { Write-Host "  [FAIL] 第一层失败: $leaf" -ForegroundColor Red }
            $jobs += [pscustomobject]@{
                Success   = $r.Success
                Source    = $r.Task.Entry
                Stage0Dir = $r.Task.TargetDir
                Name      = $r.Task.Name
                CleanupEntries = if ($r.Success) { @($r.Task.Entry) } else { @() }
            }
        }
        Write-Host ""
    }

    $successfulJobs = @($jobs | Where-Object { $_.Success })
    $resumedJobs = @(Get-ResumableStage0Jobs -ExistingJobs $successfulJobs)
    if ($resumedJobs.Count -gt 0) {
        Write-Host "`n恢复已有 output0 中间任务: $($resumedJobs.Count) 个" -ForegroundColor Yellow
        $successfulJobs = @($successfulJobs + $resumedJobs)
    }

    # 内层分卷被拆装进多个外层源时，把分散在各 stage0 目录的同组分卷聚齐并合并链（详见函数注释）
    $successfulJobs = @(Merge-SplitVolumeGroups -Jobs $successfulJobs)

    Write-Host "`n步骤 2: 中间层 output0\<入口名> -> output1\<入口名>\<压缩包名>" -ForegroundColor Yellow
    Write-Host "----------------------------------------"
    $chainResults = @()
    $allMiddleTasks = @()
    foreach ($job in $successfulJobs) {
        $chain = [pscustomobject]@{
            Name              = $job.Name
            Job               = $job
            Success           = $false
            Stage2Success     = $false
            HasMiddleTasks    = $false
            MiddleFailedCount = 0
            HasFinalTasks     = $false
            FailedCount       = 0
            FailedStage       = ""
            Stage1Dir         = $null
            CleanupEntries    = @($job.CleanupEntries | Where-Object { $null -ne $_ })
        }

        $targetRoot = Join-Path $Output1 $job.Name
        New-DirectoryIfMissing -Path $targetRoot
        $chain.Stage1Dir = $targetRoot
        Write-Host "[$($job.Name)] output0\$($job.Name) -> output1\$($job.Name)\<压缩包名>" -ForegroundColor Cyan
        $middleTasks = @(Get-IntermediateLayerTasks -SourceDir $job.Stage0Dir -TargetRoot $targetRoot -ArchiveKey $Password)
        if ($middleTasks.Count -eq 0) {
            Write-Host "[中间层] 未发现可解压的压缩包" -ForegroundColor Gray
        } else {
            $chain.HasMiddleTasks = $true
            foreach ($t in $middleTasks) { $t | Add-Member -NotePropertyName Chain -NotePropertyValue $chain }
            $allMiddleTasks += $middleTasks
        }
        $chainResults += $chain
    }

    foreach ($r in @(Invoke-ExtractionBatch -Tasks $allMiddleTasks -ThrottleLimit $Parallel)) {
        $leaf = Split-Path -Leaf $r.Task.Entry.Path
        if ($r.Success) { Write-Host "  [OK] 中间层 完成: $leaf" -ForegroundColor Green }
        else { Write-Host "  [FAIL] 中间层 失败: $leaf" -ForegroundColor Red }
        $chain = $r.Task.Chain
        $chain.CleanupEntries = @($chain.CleanupEntries + $r.Task.Entry)
        if (-not $r.Success) { $chain.MiddleFailedCount++ }
    }

    foreach ($chain in $chainResults) {
        $chain.Stage2Success = $chain.HasMiddleTasks -and ($chain.MiddleFailedCount -eq 0)
        if (-not $chain.Stage2Success) { $chain.FailedStage = "中间层" }
    }
    Write-Host ""

    Write-Host "`n步骤 3: 最终层 output1\<入口名> -> output (smart)" -ForegroundColor Yellow
    Write-Host "----------------------------------------"
    $allFinalTasks = @()
    foreach ($chain in $chainResults) {
        $job = $chain.Job
        if (-not $chain.Stage2Success) {
            Write-Host "[SKIP] 最终层跳过: $($job.Name)（中间层未完整成功）" -ForegroundColor Yellow
            continue
        }
        $sourceDir = $chain.Stage1Dir
        if (-not (Test-Path -LiteralPath $sourceDir)) {
            Write-Host "[SKIP] 中间目录不存在: $sourceDir" -ForegroundColor Yellow
            $chain.FailedStage = "最终层"
            continue
        }
        Write-Host "[$($job.Name)] output1\$($job.Name) -> output (smart)" -ForegroundColor Cyan
        $finalTasks = @(Get-FinalLayerTasks -SourceDir $sourceDir -ArchiveKey $Password)
        if ($finalTasks.Count -eq 0) {
            Write-Host "[最终层] 未发现可解压的压缩包" -ForegroundColor Gray
        } else {
            $chain.HasFinalTasks = $true
            foreach ($t in $finalTasks) { $t | Add-Member -NotePropertyName Chain -NotePropertyValue $chain }
            $allFinalTasks += $finalTasks
        }
    }

    foreach ($r in @(Invoke-ExtractionBatch -Tasks $allFinalTasks -ThrottleLimit $Parallel)) {
        Complete-FinalLayerResult -Result $r -LayerName "最终层"
        $chain = $r.Task.Chain
        $chain.CleanupEntries = @($chain.CleanupEntries + $r.Task.Entry)
        if (-not $r.Success) { $chain.FailedCount++ }
    }

    Write-Host ""
    foreach ($chain in $chainResults) {
        if ($chain.Stage2Success -and -not $chain.FailedStage) {
            $chain.Success = $chain.HasFinalTasks -and ($chain.FailedCount -eq 0)
            if (-not $chain.Success) { $chain.FailedStage = "最终层" }
        }
        if ($chain.Success) { Write-Host "[CHAIN OK] $($chain.Name)" -ForegroundColor Green }
        else { Write-Host "[CHAIN FAIL] $($chain.Name): $($chain.FailedStage)" -ForegroundColor Red }
    }
    Write-Host ""

    Invoke-CompletedChainCleanup -Chains $chainResults
    Remove-JunkFiles -Chains $chainResults
    if ($DeleteFlag) {
        Write-Host "`n清点空文件夹..." -ForegroundColor Yellow
        Write-Host "----------------------------------------"
        Remove-IntermediateDirsIfEmpty -Dirs @($Output0, $Output1)
        Remove-EmptyDirs -Root $WorkDir -ProtectDirs @($Output)
    }
}

# 深度1：直接解压到 output\<相对路径>，不还原 mp4；每个入口解压成功后即删除其源（深度1天然即整链）
function Invoke-DirectPipeline {
    New-DirectoryIfMissing -Path $Output

    Write-Host "解压 .zip / .7z / .rar / 各类分卷 -> output（保持相对路径）" -ForegroundColor Yellow
    Write-Host "----------------------------------------"
    $entries = @(Get-ArchiveEntrypoints -RootDir $WorkDir -ExcludeDirs @($Output))
    if ($entries.Count -eq 0) {
        Write-Host "未发现可解压的压缩包" -ForegroundColor Gray
    } else {
        # 收集任务：每个入口预创建 output\<相对路径>\.__unpack_<名> 隔离临时目录（串行预分配）
        $tasks = @()
        foreach ($entry in $entries) {
            $relDir = Get-RelativeDirectory -RootDir $WorkDir -ChildDir $entry.Dir
            $targetDir = if ($relDir) { Join-Path $Output $relDir } else { $Output }
            New-DirectoryIfMissing -Path $targetDir
            $tmp = Get-UniqueDirectoryPath -DirectoryPath (Join-Path $targetDir (".__unpack_" + (Get-SafeFolderName -Name $entry.Base)))
            New-DirectoryIfMissing -Path $tmp
            $tasks += [pscustomobject]@{ Entry = $entry; TargetDir = $tmp; ArchiveKey = $Password; FinalDir = $targetDir }
        }

        foreach ($r in @(Invoke-ExtractionBatch -Tasks $tasks -ThrottleLimit $Parallel)) {
            $leaf = Split-Path -Leaf $r.Task.Entry.Path
            if ($r.Success) {
                Move-ExtractedContentIntoDir -TmpDir $r.Task.TargetDir -TargetDir $r.Task.FinalDir
                Write-Host "  [OK] 成功: $leaf" -ForegroundColor Green
                if ($DeleteFlag) {
                    if (Remove-ArchiveGroup -Entry $r.Task.Entry) { Write-Host "  [DELETE] 已删除源压缩包/分卷" -ForegroundColor DarkGray }
                }
            } else {
                Remove-FailedExtractionTemp -TmpDir $r.Task.TargetDir
                Write-Host "  [FAIL] 失败（源文件已保留）: $leaf" -ForegroundColor Red
            }
        }
        Write-Host ""
    }

    if ($DeleteFlag) {
        Write-Host "清理空文件夹..." -ForegroundColor Yellow
        Remove-EmptyDirs -Root $WorkDir -ProtectDirs @($Output)
    }
}

# yejiang split：保留结构，逐链解压，Step3 可选结构保留 / 平铺
function Invoke-YejiangSplitPipeline {
    param([bool]$Flatten)

    foreach ($dir in @($Output0, $Output)) { New-DirectoryIfMissing -Path $dir }
    $excludeDirs = @($Output0, $Output)

    Write-Host "步骤 1: 还原 .mp4 -> .zip" -ForegroundColor Yellow
    Write-Host "----------------------------------------"
    Convert-Mp4ToZip -ExcludeDirs $excludeDirs

    $sources = @(Get-ArchiveEntrypoints -RootDir $WorkDir -ExcludeDirs $excludeDirs)
    $modeText = if ($Flatten) { "平铺到 output 根目录" } else { "保留相对路径+压缩包名目录结构" }
    Write-Host "`n步骤 2/3: 逐链解压（Step3 模式：$modeText）" -ForegroundColor Yellow
    Write-Host "----------------------------------------"

    $chains = @()
    $step2Tasks = @()
    foreach ($source in $sources) {
        $chain = [pscustomobject]@{
            Name           = $source.Base
            Success        = $false
            HasStep3Tasks  = $false
            FailedCount    = 0
            FailedStage    = ""
            Stage2Dir      = $null
            CleanupEntries = @($source)
        }

        $relDir = Get-RelativeDirectory -RootDir $WorkDir -ChildDir $source.Dir
        $stage2Base = if ($relDir) { Join-Path (Join-Path $Output0 $relDir) (Get-SafeFolderName -Name $source.Base) } else { Join-Path $Output0 (Get-SafeFolderName -Name $source.Base) }
        Write-Host "[CHAIN] $($source.Base)" -ForegroundColor Cyan
        $stage2Dir = Get-UniqueDirectoryPath -DirectoryPath $stage2Base
        if ($stage2Dir -ne $stage2Base) {
            Write-Host "  [RENAME] 目标目录已存在，改用: $(Split-Path -Leaf $stage2Dir)" -ForegroundColor Yellow
        }
        New-DirectoryIfMissing -Path $stage2Dir
        $chain.Stage2Dir = $stage2Dir
        $step2Tasks += [pscustomobject]@{ Entry = $source; TargetDir = $stage2Dir; ArchiveKey = $Password; Chain = $chain }
        $chains += $chain
    }

    foreach ($r in @(Invoke-ExtractionBatch -Tasks $step2Tasks -ThrottleLimit $Parallel)) {
        $leaf = Split-Path -Leaf $r.Task.Entry.Path
        if ($r.Success) { Write-Host "  [OK] Step2 完成: $leaf" -ForegroundColor Green }
        else {
            $r.Task.Chain.FailedStage = "Step2"
            Write-Host "  [FAIL] Step2 失败: $leaf" -ForegroundColor Red
        }
    }
    Write-Host ""

    # 中间包伪装成 .jpg 的先还原为 .zip（详见函数注释）
    foreach ($c in @($chains | Where-Object { -not $_.FailedStage })) { Convert-JpgToZip -RootDir $c.Stage2Dir }

    # 内层分卷被拆装进多个外层源时，聚齐分散在各 Step2 目录的同组分卷并合并链（详见函数注释）
    foreach ($c in $chains) { $c | Add-Member -NotePropertyName Stage0Dir -NotePropertyValue $c.Stage2Dir }
    $chains = @(Merge-SplitVolumeGroups -Jobs @($chains | Where-Object { -not $_.FailedStage })) + @($chains | Where-Object { $_.FailedStage })

    $step3Tasks = @()
    foreach ($chain in $chains) {
        if ($chain.FailedStage) { continue }
        $step3Entries = @(Get-ArchiveEntrypoints -RootDir $chain.Stage2Dir)
        if ($step3Entries.Count -eq 0) {
            Write-Host "[STEP3] $($chain.Name): 未发现可解压的中间压缩包" -ForegroundColor Yellow
            continue
        }
        $chain.HasStep3Tasks = $true
        foreach ($a in $step3Entries) {
            $chain.CleanupEntries = @($chain.CleanupEntries + $a)
            if ($Flatten) {
                New-DirectoryIfMissing -Path $Output
                $tmp = Get-UniqueDirectoryPath -DirectoryPath (Join-Path $Output (".__unpack_" + (Get-SafeFolderName -Name $a.Base)))
                New-DirectoryIfMissing -Path $tmp
                $step3Tasks += [pscustomobject]@{ Entry = $a; TargetDir = $tmp; ArchiveKey = $Password; Chain = $chain; Kind = 'flatten' }
            } else {
                $relDir2 = Get-RelativeDirectory -RootDir $Output0 -ChildDir $a.Dir
                $desired = if ($relDir2) { Join-Path (Join-Path $Output $relDir2) (Get-SafeFolderName -Name $a.Base) } else { Join-Path $Output (Get-SafeFolderName -Name $a.Base) }
                $target = Get-UniqueDirectoryPath -DirectoryPath $desired
                if ($target -ne $desired) {
                    Write-Host "  [RENAME] 目标目录已存在，改用: $(Split-Path -Leaf $target)" -ForegroundColor Yellow
                }
                New-DirectoryIfMissing -Path $target
                $step3Tasks += [pscustomobject]@{ Entry = $a; TargetDir = $target; ArchiveKey = $Password; Chain = $chain; Kind = 'named' }
            }
        }
    }

    foreach ($r in @(Invoke-ExtractionBatch -Tasks $step3Tasks -ThrottleLimit $Parallel)) {
        $chain = $r.Task.Chain
        $leaf = Split-Path -Leaf $r.Task.Entry.Path
        if ($r.Task.Kind -eq 'flatten') {
            if ($r.Success) { Move-ExtractedContentIntoDir -TmpDir $r.Task.TargetDir -TargetDir $Output }
            else { Remove-FailedExtractionTemp -TmpDir $r.Task.TargetDir }
        }
        if ($r.Success) { Write-Host "  [OK] Step3 完成: $leaf" -ForegroundColor Green }
        else {
            $chain.FailedCount++
            Write-Host "  [FAIL] Step3 失败: $leaf" -ForegroundColor Red
        }
    }

    Write-Host ""
    foreach ($chain in $chains) {
        if ($chain.FailedStage -eq "Step2") {
            Write-Host "[CHAIN FAIL] $($chain.Name): Step2（源文件保留）" -ForegroundColor Red
            continue
        }
        $chain.Success = $chain.HasStep3Tasks -and ($chain.FailedCount -eq 0)
        if ($chain.Success) { Write-Host "[CHAIN OK] $($chain.Name)" -ForegroundColor Green }
        else { $chain.FailedStage = "Step3"; Write-Host "[CHAIN FAIL] $($chain.Name): Step3（源文件保留）" -ForegroundColor Red }
    }
    Write-Host ""

    Invoke-CompletedChainCleanup -Chains $chains
    if ($DeleteFlag) {
        Write-Host "`n清点空文件夹..." -ForegroundColor Yellow
        Write-Host "----------------------------------------"
        Remove-IntermediateDirsIfEmpty -Dirs @($Output0)
        Remove-EmptyDirs -Root $WorkDir -ProtectDirs @($Output)
    }
}

function Invoke-YejiangPipeline {
    param([string]$SubMode)
    switch ($SubMode) {
        'simple'           { Invoke-StandardPipeline -JpgToZip }
        'split-structured' { Invoke-YejiangSplitPipeline -Flatten $false }
        'split-flatten'    { Invoke-YejiangSplitPipeline -Flatten $true }
    }
}

# ==================== 主入口 ====================
$profileKeys = @($Profiles.Keys)
$menuOptions = $profileKeys | ForEach-Object {
    $p = $Profiles[$_]
    $desc = switch ($p.Pipeline) {
        'standard'    { "mp4->output0->output (smart)" }
        'three-stage' { "mp4->output0->output1->output (smart)" }
        'direct'      { "direct, keep rel path, no mp4 rename" }
        'yejiang'     { "WinRAR, simple / split sub-modes" }
    }
    "$_  ($desc)"
}

$choice = Show-Menu -Title "Extract - Select Source" -Options $menuOptions
if ($choice -eq -1) { Write-Host "已取消" -ForegroundColor Gray; exit 0 }

$selectedKey = $profileKeys[$choice]
$prof = $Profiles[$selectedKey]

# yejiang 二级菜单
$yejiangSubMode = $null
if ($prof.Pipeline -eq 'yejiang') {
    $subOptions = @(
        "simple (mp4->output0->output smart)",
        "split (keep dir structure)",
        "split (flatten to output root)"
    )
    $subChoice = Show-Menu -Title "yejiang - Select Mode" -Options $subOptions
    if ($subChoice -eq -1) { Write-Host "已取消" -ForegroundColor Gray; exit 0 }
    $yejiangSubMode = @('simple', 'split-structured', 'split-flatten')[$subChoice]
}

# 设置脚本级运行参数，供各管线/层级函数读取
$Password  = $prof.Password
$JunkFiles = $prof.JunkFiles

# 工具检查
[Console]::Clear()
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  $selectedKey 解压管线（WinRAR）" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

if (-not (Test-Path -LiteralPath $WinRarExe)) {
    Write-Host "错误: 未找到 WinRAR" -ForegroundColor Red
    Write-Host "路径: $WinRarExe" -ForegroundColor Red
    Read-Host "按回车键退出"; exit 1
}
Write-Host "[OK] WinRAR: $WinRarExe" -ForegroundColor Green
Write-Host "工作目录: $(ConvertTo-PlainPath $WorkDir)" -ForegroundColor Gray
if (-not $DeleteFlag) { Write-Host "KeepFiles: 已启用（不删除任何源文件）" -ForegroundColor Gray }
if ($Parallel -gt 1) { Write-Host "并行度: $Parallel" -ForegroundColor Gray }
Write-Host ""

# 执行管线
switch ($prof.Pipeline) {
    'standard'    { Invoke-StandardPipeline }
    'three-stage' { Invoke-ThreeStagePipeline }
    'direct'      { Invoke-DirectPipeline }
    'yejiang'     { Invoke-YejiangPipeline -SubMode $yejiangSubMode }
}

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "全部完成" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""
Read-Host "按回车键退出"
