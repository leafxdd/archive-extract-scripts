#Requires -Version 5.1
<#
.SYNOPSIS
    FLYYZ/yecgaa 手动分类融合解压脚本（全 WinRAR 版）
.DESCRIPTION
    1. 扫描工作目录中的 .mp4 与裸压缩包（zip/7z/rar/各类分卷，非 F_*/Y_* 编号名），
       对每个来源弹出方向键菜单手动选择管线：FLYYZ（密码 FLYYZ）/ yecgaa（密码 yecgaa）/ 跳过。
       全部询问完毕后才开始处理（需先知道每组总数，才能确定编号补零宽度）。
    2. 还原/改名为编号名：.mp4 -> F_1.zip、F_2.zip…（yecgaa 组为 Y_1.zip…）；
       裸压缩包整组改名并保留真实扩展名（F_3.7z、F_4.zip+F_4.z01…）。
       组内数量达两位数时补零（F_01），三位数 F_001，以此类推。
    3. 第一层：编号名入口（F_xx.zip / F_xx.7z 等）解压到 output0\FLYYZ\F_xx\，Y_xx 同理。
    4. 最终层：把 output0\<来源>\<编号名>\ 中发现的压缩包全部解压到 output\<编号名>\
       （输出不再分来源，密码仍按组区分；不做 smart 判断，固定落到编号名目录）。
    5. 只有整条解压链全部成功后，才删除该链的源文件与中间压缩包；失败链保留以便排查。
.NOTES
    全部解压均使用 WinRAR，不再依赖 7-Zip。
    退出码 0 但未解出任何内容（头加密 7z 遇错误密码的典型表现）一律按失败处理，避免误删。
    -Parallel N 可让最多 N 个 WinRAR 同时解压（默认 1 = 串行）；落位与删除始终串行。
    SSD 建议 2-4，机械硬盘建议保持 1（并行寻道反而更慢）。#>


param(
    [string]$WorkDir = $PSScriptRoot,
    [switch]$KeepFiles = $false,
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
    }
    yecgaa = [pscustomobject]@{
        Key      = "yecgaa"
        Display  = "yecgaa"
        Password = "yecgaa"
        Prefix   = "Y"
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

function Test-IsUnderPath {
    param(
        [Parameter(Mandatory)][string]$ChildPath,
        [Parameter(Mandatory)][string]$ParentPath
    )
    $child = Get-NormalizedPath $ChildPath
    $parent = Get-NormalizedPath $ParentPath
    return ($child -ieq $parent) -or ($child.StartsWith($parent + '\', [System.StringComparison]::OrdinalIgnoreCase))
}

function Test-IsUnderAnyPath {
    param(
        [Parameter(Mandatory)][string]$ChildPath,
        [string[]]$ParentPaths = @()
    )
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

# 解压失败的隔离临时目录：空则删除，有残留则保留供排查。
function Remove-FailedExtractionTemp {
    param([Parameter(Mandatory)][string]$TmpDir)

    if (-not (Test-Path -LiteralPath $TmpDir)) { return }
    $leftover = @(Get-ChildItem -LiteralPath $TmpDir -Force -ErrorAction SilentlyContinue)
    if ($leftover.Count -eq 0) { Remove-Item -LiteralPath $TmpDir -Force -ErrorAction SilentlyContinue }
    else { Write-Host "  [KEEP] 解压失败，保留临时目录: $(Split-Path -Leaf $TmpDir)" -ForegroundColor Yellow }
}

# ==================== 管线处理 ====================
# 手动分类初始来源并统一编号：.mp4 还原为 F_x.zip / Y_x.zip；裸压缩包（zip/7z/rar/各类分卷，
# 非 F_*/Y_* 编号名）整组改名为编号名并保留真实扩展名（F_3.7z、F_4.zip+F_4.z01…）。
# 已是编号名的入口属上次运行遗留，步骤 1 按名字前缀直接进管线，不重复询问。
function Convert-ClassifiedSources {
    param([string[]]$ExcludeDirs)

    $mp4Files = @(Get-FilesWithPrunedDirs -RootDir $WorkDir -ExcludeDirs $ExcludeDirs |
        Where-Object { $_.Extension -ieq '.mp4' })
    $rawEntries = @(Get-ArchiveEntrypoints -RootDir $WorkDir -ExcludeDirs $ExcludeDirs |
        Where-Object { $null -eq (Get-ProfileForName -BaseName $_.Base) })

    if ($mp4Files.Count -eq 0 -and $rawEntries.Count -eq 0) {
        Write-Host "未发现待分类的 .mp4 / 压缩包文件" -ForegroundColor Gray
        return
    }

    # 先把所有来源逐个问完：补零宽度取决于每组总数（.mp4 与裸压缩包合并计数），必须在改名前确定。
    $classified = @()
    $skipped = 0
    foreach ($file in $mp4Files) {
        $archiveProfile = Select-ProfileForFile -DisplayName $file.Name
        if ($null -eq $archiveProfile) {
            $skipped++
            continue
        }
        $classified += [pscustomobject]@{ Kind = 'mp4'; File = $file; Entry = $null; Profile = $archiveProfile }
    }
    foreach ($entry in $rawEntries) {
        $display = "{0}（{1}）" -f (Split-Path -Leaf $entry.Path), (Get-EntryLabel -Entry $entry)
        $archiveProfile = Select-ProfileForFile -DisplayName $display
        if ($null -eq $archiveProfile) {
            $skipped++
            continue
        }
        $classified += [pscustomobject]@{ Kind = 'archive'; File = $null; Entry = $entry; Profile = $archiveProfile }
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

        if ($item.Kind -eq 'mp4') {
            $desiredZipPath = Join-Path $item.File.DirectoryName ($newBase + ".zip")
            $zipPath = Get-UniqueFilePath -FilePath $desiredZipPath
            try {
                Rename-Item -LiteralPath $item.File.FullName -NewName (Split-Path -Leaf $zipPath) -ErrorAction Stop
                Write-Host "[RENAME] $($item.File.Name) -> $(Split-Path -Leaf $zipPath) [$($item.Profile.Display)]" -ForegroundColor Green
            } catch {
                Write-Host "[ERROR] MP4 重命名失败: $($item.File.Name) - $_" -ForegroundColor Red
            }
        } else {
            # 失败时 Rename-ArchiveGroup 已输出错误并回滚，保留原名（步骤 1 会按未分类跳过，下次可重试）
            $oldLeaf = Split-Path -Leaf $item.Entry.Path
            $renamed = Rename-ArchiveGroup -Entry $item.Entry -NewBase $newBase
            if ($null -ne $renamed) {
                $newLeaf = $renamed.Base + $oldLeaf.Substring($item.Entry.Base.Length)
                $volNote = if ($renamed.Count -gt 1) { "（整组 $($renamed.Count) 卷）" } else { "" }
                Write-Host "[RENAME] $oldLeaf -> $newLeaf$volNote [$($item.Profile.Display)]" -ForegroundColor Green
            }
        }
    }
}

# 收集一个源目录的最终层任务：每个内层入口对应一个预创建的隔离临时目录 output\.__unpack_<编号名>_<档名>
function Get-FinalLayerTasks {
    param(
        [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][string]$FinalDir,
        [Parameter(Mandatory)][string]$ArchiveKey
    )

    $entries = @(Get-ArchiveEntrypoints -RootDir $SourceDir)
    if ($entries.Count -eq 0) { return @() }

    New-DirectoryIfMissing -Path $Output
    $tasks = @()
    foreach ($entry in $entries) {
        $baseName = Get-SafeFolderName -Name $entry.Base
        $tmpTarget = Get-UniqueDirectoryPath -DirectoryPath (Join-Path $Output (".__unpack_" + (Split-Path -Leaf $FinalDir) + "_" + $baseName))
        New-DirectoryIfMissing -Path $tmpTarget
        $tasks += [pscustomobject]@{ Entry = $entry; TargetDir = $tmpTarget; ArchiveKey = $ArchiveKey; FinalDir = $FinalDir }
    }
    return @($tasks)
}

# 最终层收割：成功把全部内容移入编号目录、失败清理临时目录（串行，绝不并发）
function Complete-FinalLayerResult {
    param(
        [Parameter(Mandatory)][pscustomobject]$Result,
        [Parameter(Mandatory)][string]$LayerName
    )

    $leaf = Split-Path -Leaf $Result.Task.Entry.Path
    if ($Result.Success) {
        Move-ExtractedContentIntoNamedDir -TmpDir $Result.Task.TargetDir -TargetDir $Result.Task.FinalDir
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
    foreach ($groupKey in @('FLYYZ', 'yecgaa')) {
        $groupRoot = Join-Path $Output0 $groupKey
        if (-not (Test-Path -LiteralPath $groupRoot)) { continue }

        foreach ($dir in @(Get-ChildItem -LiteralPath $groupRoot -Directory -Force -ErrorAction SilentlyContinue)) {
            $dirKey = Get-NormalizedPath -Path $dir.FullName
            if ($knownStage0Dirs.ContainsKey($dirKey)) { continue }
            if (@(Get-ArchiveEntrypoints -RootDir $dir.FullName).Count -eq 0) { continue }

            Write-Host "[RESUME] output0\$groupKey\$($dir.Name)" -ForegroundColor Cyan
            $resumedJobs += [pscustomobject]@{
                Success   = $true
                Profile   = $Profiles[$groupKey]
                Source    = $null
                Stage0Dir = $dir.FullName
                Name      = $dir.Name
                CleanupEntries = @()
                Resumed   = $true
            }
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
Write-Host ""

foreach ($dir in @($Output0, $Output)) { New-DirectoryIfMissing -Path $dir }
$excludeDirs = @($Output0, $Output)

Write-Host "步骤 0: 手动分类 .mp4 / 裸压缩包 -> F_* / Y_* 编号名" -ForegroundColor Yellow
Write-Host "----------------------------------------"
Convert-ClassifiedSources -ExcludeDirs $excludeDirs

Write-Host "`n步骤 1: 初始入口 -> output0\<来源>\<编号名>" -ForegroundColor Yellow
Write-Host "----------------------------------------"
$initialEntries = @(Get-ArchiveEntrypoints -RootDir $WorkDir -ExcludeDirs $excludeDirs)
$jobs = @()
if ($initialEntries.Count -eq 0) {
    Write-Host "未发现可处理的初始压缩包" -ForegroundColor Gray
} else {
    $stage0Tasks = @()
    foreach ($entry in $initialEntries) {
        $archiveProfile = Get-ProfileForName -BaseName $entry.Base
        if ($null -eq $archiveProfile) {
            Write-Host "[SKIP] 未分类入口（非 F_*/Y_* 编号名）: $(Split-Path -Leaf $entry.Path)" -ForegroundColor DarkGray
            continue
        }

        Write-Host "[ARCHIVE] $(Split-Path -Leaf $entry.Path) [$($archiveProfile.Display)]" -ForegroundColor Cyan
        $targetName = Get-SafeFolderName -Name $entry.Base
        $desired = Join-Path (Join-Path $Output0 $archiveProfile.Key) $targetName
        $targetDir = Get-UniqueDirectoryPath -DirectoryPath $desired
        if ($targetDir -ne $desired) {
            Write-Host "  [RENAME] 目标目录已存在，改用: $(Split-Path -Leaf $targetDir)" -ForegroundColor Yellow
        }
        New-DirectoryIfMissing -Path $targetDir
        $stage0Tasks += [pscustomobject]@{ Entry = $entry; TargetDir = $targetDir; ArchiveKey = $archiveProfile.Password; Name = (Split-Path -Leaf $targetDir); Profile = $archiveProfile }
    }

    foreach ($r in @(Invoke-ExtractionBatch -Tasks $stage0Tasks -ThrottleLimit $Parallel)) {
        $leaf = Split-Path -Leaf $r.Task.Entry.Path
        if ($r.Success) { Write-Host "  [OK] 第一层完成 [$($r.Task.Profile.Display)]: $leaf" -ForegroundColor Green }
        else { Write-Host "  [FAIL] 第一层失败 [$($r.Task.Profile.Display)]: $leaf" -ForegroundColor Red }
        $jobs += [pscustomobject]@{
            Success   = $r.Success
            Profile   = $r.Task.Profile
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

Write-Host "`n步骤 2: output0\<来源>\<编号名> -> output\<编号名>" -ForegroundColor Yellow
Write-Host "----------------------------------------"
$chainResults = @()
$allFinalTasks = @()
foreach ($job in $successfulJobs) {
    $chain = [pscustomobject]@{
        Name           = $job.Name
        Profile        = $job.Profile
        Job            = $job
        Success        = $false
        HasFinalTasks  = $false
        FailedCount    = 0
        FailedStage    = ""
        CleanupEntries = @($job.CleanupEntries | Where-Object { $null -ne $_ })
    }

    # 整条链共用一个最终目录；上一批遗留的同名目录自动避让（F_01 -> F_01__2）。
    $desiredFinalDir = Join-Path $Output $job.Name
    $finalDir = Get-UniqueDirectoryPath -DirectoryPath $desiredFinalDir
    if ($finalDir -ne $desiredFinalDir) {
        Write-Host "  [RENAME] output\$($job.Name) 已存在，本批改用: $(Split-Path -Leaf $finalDir)" -ForegroundColor Yellow
    }

    Write-Host "[$($job.Profile.Display)] $($job.Name): output0\$($job.Profile.Key)\$($job.Name) -> output\$(Split-Path -Leaf $finalDir)" -ForegroundColor Cyan
    $finalTasks = @(Get-FinalLayerTasks -SourceDir $job.Stage0Dir -FinalDir $finalDir -ArchiveKey $job.Profile.Password)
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

if ($DeleteFlag) { Invoke-CompletedChainCleanup -Chains $chainResults }

if ($DeleteFlag) {
    Write-Host "`n清点空文件夹..." -ForegroundColor Yellow
    Write-Host "----------------------------------------"
    Remove-IntermediateDirsIfEmpty -Dirs @($Output0)
    Remove-EmptyDirs -Root $WorkDir -ProtectDirs @($Output)
}

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "全部完成" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""
Read-Host "按回车键退出"
