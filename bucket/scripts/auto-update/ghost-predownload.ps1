#Requires -Version 5.1
<#
.SYNOPSIS
    用 Ghost Downloader 的 CLI（ghd）把待更新/待安装应用预下载到 Scoop 缓存。
.DESCRIPTION
    两种入口共用本脚本：
      - 计划任务 auto-update.ps1 步骤 2.1：不传 -Apps（-Command 默认 auto），枚举全部 outdated 应用
      - 交互式 scoop 包装函数：传 -Apps 与 -Command，显式应用
    参数：
      -Apps       显式应用列表（可带 bucket/ 前缀；不支持 @version、URL、本地 json，交回 Scoop 处理）
      -Command    auto（全量 outdated）/ install（显式应用，不筛版本）/ update（仅 outdated，除非 -Force）/
                  download（显式应用）
      -Force      update 时忽略 outdated 判断（对应 scoop update -f）
      -Arch       覆盖默认架构（对应 scoop install/download -a|--arch）
      -TimeoutSec ghd wait 阻塞上限（默认 900 秒）
    流程：
      1) 加载 Scoop 库，用 Get-Manifest 取 manifest（未安装应用走 Find-AppBucket）
      2) 按 cache_path 规则算出每个 URL 的缓存路径与期望哈希；完整缓存（无 .aria2/.ghd 控制文件）直接跳过
      3) 逐个 ghd add（Ghost 内置 GitHub 镜像 + 多分片）下载到 Scoop cache
      4) 一次 ghd wait 阻塞等待全部任务（Process.WaitForExit 包装超时）
      5) 逐个确认任务 completed 且哈希匹配：通过则保留文件并移除任务；否则删半成品，交回 Scoop 内置下载器
    副作用：ghd 会在后台拉起 Ghost 主程序；脚本开始时记录它原本是否在运行，若原本未运行，结束时
      （含全部提交失败提前返回）停掉本次拉起的实例，避免 Scoop 把 ghost-downloader-3 判为运行中而跳过更新。
    依赖：Daru bucket 的 ghost-downloader-3（提供 bin\ghd.exe）；未安装时静默跳过。
#>
param(
    [Parameter(Mandatory = $true)][string]$ScoopHome,
    [string[]]$Apps,
    [ValidateSet('auto', 'install', 'update', 'download')][string]$Command = 'auto',
    [switch]$Force,
    [string]$Arch,
    [int]$TimeoutSec = 900
)

$ErrorActionPreference = 'Continue'

# 统一用 .NET 计算文件哈希：PS5.1 下 PSModulePath 可能被 pwsh 7 污染导致 Get-FileHash 不可用
function Get-FileHashHex([string]$Path, [string]$Algo) {
    $map = @{ sha256 = 'SHA256'; sha1 = 'SHA1'; md5 = 'MD5'; sha512 = 'SHA512' }
    $algName = $map[$Algo]
    if (-not $algName) { return $null }
    $hashAlg = [System.Security.Cryptography.HashAlgorithm]::Create($algName)
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $bytes = $hashAlg.ComputeHash($fs)
        return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLower()
    } finally {
        $fs.Dispose()
        $hashAlg.Dispose()
    }
}

# 复刻 Scoop core.ps1 的 cache_path（仅用 .NET，避免 PS5.1 下 Get-FileHash 不可用）
function Get-CachePath([string]$App, [string]$Version, [string]$Url) {
    $underscoredUrl = $Url -replace '[^\w\.\-]+', '_'
    $filePath = Join-Path $cachedir "$App#$Version#$underscoredUrl"
    if (Test-Path -LiteralPath $filePath) { return $filePath }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Url)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLower().Substring(0, 7)
    } finally { $sha.Dispose() }
    $extension = [System.IO.Path]::GetExtension($Url)
    return ($filePath -replace [regex]::Escape($underscoredUrl), "$hash$extension")
}

# Ghost 未安装：静默跳过，不影响正常更新流程
$ghd = Join-Path $ScoopHome 'apps\ghost-downloader-3\current\bin\ghd.exe'
if (-not (Test-Path -LiteralPath $ghd)) { return }

# 记录 Ghost 主程序是否本来就在运行：ghd 会自动在后台拉起它，
# 若原来没运行，脚本结束时停掉我们拉起的实例，避免 Scoop 把 ghost-downloader-3 判为运行中而跳过更新
$ghostProcName = 'Ghost-Downloader-3'
$ghostWasRunning = $null -ne (Get-Process -Name $ghostProcName -ErrorAction SilentlyContinue)
$scriptStartedAt = Get-Date

# 还原现场：Ghost 原未运行 → 停掉本次由 ghd 拉起的实例（只杀脚本开始后启动的，避免误杀用户刚手动打开的）
# 各出口（全部提交失败提前返回 / 正常结束）都调用，保证不留后台进程干扰 Scoop 更新自身
function Stop-GhostIfLaunched {
    if ($ghostWasRunning) { return }
    foreach ($gp in @(Get-Process -Name $ghostProcName -ErrorAction SilentlyContinue)) {
        try {
            if ($gp.StartTime -ge $scriptStartedAt) {
                $gp.Kill()
                [void]$gp.WaitForExit(5000)
            }
        } catch { }
    }
}

$libDir = Join-Path $ScoopHome 'apps\scoop\current\lib'
try {
    . (Join-Path $libDir 'core.ps1')
    . (Join-Path $libDir 'buckets.ps1')
    . (Join-Path $libDir 'manifest.ps1')
    . (Join-Path $libDir 'versions.ps1')
} catch {
    Write-Host "Ghost 预下载：加载 Scoop 库失败，跳过（$($_.Exception.Message)）"
    return
}

$arch = Get-DefaultArchitecture
if ($Arch) {
    try { $arch = Format-ArchitectureString $Arch } catch { }
}
$targets = New-Object System.Collections.Generic.List[object]

if ($Apps -and $Apps.Count -gt 0) {
    # 显式应用：未安装也支持；URL / 本地 json / @version 交给 Scoop 自己处理
    foreach ($raw in $Apps) {
        $a = ([string]$raw).Trim()
        if (-not $a -or $a -eq 'scoop') { continue }
        if ($a -match '://' -or $a -match '@' -or $a -like '*.json' -or (Test-Path -LiteralPath $a)) { continue }
        try {
            $name, $mf, $bucket, $url = Get-Manifest $a
            if (-not $name -or -not $mf -or -not $mf.version) { continue }
            if ($Command -eq 'update' -and -not $Force) {
                $st = app_status $name $false
                if (-not $st.outdated -or $st.hold -or $st.failed) { continue }
            }
            $targets.Add([pscustomobject]@{ App = $name; Version = $mf.version; Manifest = $mf })
        } catch { }
    }
} else {
    # 全量：枚举已安装应用（默认只取 outdated；-Force 时取全部已安装）
    Get-ChildItem (Join-Path $ScoopHome 'apps') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'scoop' } | ForEach-Object {
        $app = $_.Name
        try {
            $st = app_status $app $false
            if ($st.hold -or $st.failed) { return }
            if (-not $st.outdated -and -not $Force) { return }
            $info = install_info $app $st.version $false
            if (-not $info) { return }
            $mf = manifest $app $info.bucket $info.url
            if (-not $mf -or -not $mf.version) { return }
            $targets.Add([pscustomobject]@{ App = $app; Version = $st.latest_version; Manifest = $mf })
        } catch { }
    }
}

$jobs = New-Object System.Collections.Generic.List[object]
$seen = @{}
foreach ($t in $targets) {
    try {
        $urls = @(url $t.Manifest $arch)
        $hashes = @(hash $t.Manifest $arch)
        for ($i = 0; $i -lt $urls.Count; $i++) {
            $u = $urls[$i]
            if ($u -notmatch '^https?://') { continue }
            $cp = Get-CachePath $t.App $t.Version $u
            if ($seen.ContainsKey($cp)) { continue }
            # 已在缓存且完整（无 aria2/ghd 控制文件）：Scoop 自己会加载
            if ((Test-Path -LiteralPath $cp) -and -not (Test-Path -LiteralPath ($cp + '.aria2')) -and -not (Test-Path -LiteralPath ($cp + '.ghd'))) {
                $seen[$cp] = $true
                continue
            }
            $expected = $null; $algo = $null
            if ($i -lt $hashes.Count -and $hashes[$i]) {
                $parts = ([string]$hashes[$i]) -split ':', 2
                if ($parts.Count -eq 2) { $algo = $parts[0].ToLower(); $val = $parts[1] } else { $algo = 'sha256'; $val = $parts[0] }
                if ($algo -in @('sha256', 'sha1', 'md5', 'sha512')) { $expected = $val.ToLower() } else { $algo = $null }
            }
            $seen[$cp] = $true
            $jobs.Add([pscustomobject]@{
                App      = $t.App
                Url      = ($u -split '#')[0]
                Cache    = $cp
                Name     = (Split-Path -Leaf $cp)
                Expected = $expected
                Algo     = $algo
                TaskId   = $null
            })
        }
    } catch { }
}

if ($jobs.Count -eq 0) { return }

Write-Host ("  Ghost 预下载：{0} 个文件待拉取" -f $jobs.Count)
$active = New-Object System.Collections.Generic.List[object]

foreach ($job in $jobs) {
    try {
        $raw = (& $ghd add $job.Url -o $cachedir --name $job.Name --conflict overwrite 2>$null | Out-String)
        $res = $raw | ConvertFrom-Json
        $tid = @($res.result)[0].taskId
        if (-not $tid) { continue }
        $job.TaskId = $tid
        $active.Add($job)
        Write-Host ("  已提交 Ghost：{0} -> {1}" -f $job.App, $job.Name)
    } catch {
        Write-Host ("  提交 Ghost 失败：{0}（{1}）" -f $job.App, $_.Exception.Message)
    }
}

if ($active.Count -eq 0) { Stop-GhostIfLaunched; return }

# 一次阻塞等待全部任务；异步排空 stdout/stderr 防管道满，Process.WaitForExit 带超时
$ids = @($active | ForEach-Object { $_.TaskId })
$waitOk = $false
try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ghd
    $psi.Arguments = (@('wait') + $ids) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $null; $errTask = $null
    try {
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            try { $proc.Kill() } catch { }
            Write-Host ("  Ghost 预下载超时（{0}s），未完成部分交回 Scoop" -f $TimeoutSec)
        } elseif ($proc.ExitCode -eq 0) {
            $waitOk = $true
        }
    } finally {
        # 等异步读取收尾，避免 Dispose 时未观察到的 Task 异常
        if ($outTask) { try { [void]$outTask.Wait(2000) } catch { } }
        if ($errTask) { try { [void]$errTask.Wait(2000) } catch { } }
        $proc.Dispose()
    }
} catch {
    Write-Host ("  等待 Ghost 任务失败（{0}），交回 Scoop" -f $_.Exception.Message)
}

# 查任务状态作为 completed 判据（防止超时/失败留下的半成品被误留）
$statusMap = @{}
try {
    $parsed = ((& $ghd tasks 2>$null | Out-String) | ConvertFrom-Json)
    foreach ($tk in @($parsed.result)) { if ($tk.taskId) { $statusMap[$tk.taskId] = $tk.status } }
} catch { }

foreach ($job in $active) {
    $completed = if ($statusMap.ContainsKey($job.TaskId)) { $statusMap[$job.TaskId] -eq 'completed' } else { $waitOk }
    $kept = $false
    if ($completed -and (Test-Path -LiteralPath $job.Cache)) {
        $hashOk = $true
        if ($job.Expected) {
            $actual = Get-FileHashHex $job.Cache $job.Algo
            if ($actual -ne $job.Expected) { $hashOk = $false }
        }
        if ($hashOk) {
            & $ghd remove $job.TaskId 2>$null | Out-Null
            $kept = $true
            Write-Host ("  Ghost 预下载完成并校验通过：{0}" -f $job.App)
        } else {
            Write-Host ("  Ghost 预下载哈希不匹配，丢弃：{0}" -f $job.App)
        }
    } elseif (-not $completed) {
        Write-Host ("  Ghost 预下载未完成，交回 Scoop：{0}" -f $job.App)
    }

    if (-not $kept) {
        & $ghd remove $job.TaskId --delete-files 2>$null | Out-Null
        Remove-Item -LiteralPath ($job.Cache + '.ghd') -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $job.Cache) { Remove-Item -LiteralPath $job.Cache -Force -ErrorAction SilentlyContinue }
    }
}

# 还原现场：停掉本次由 ghd 拉起的 Ghost 实例（见上方 Stop-GhostIfLaunched）
Stop-GhostIfLaunched
