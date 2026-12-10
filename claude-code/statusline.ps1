# Claude Code status line — Windows-native port (PowerShell / pwsh).
# Mirrors statusline.sh exactly so the look is identical across OSes.
# Reads session JSON on stdin. Fields: https://code.claude.com/docs/en/statusline.md

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

$raw = [Console]::In.ReadToEnd()
$json = $null
try { $json = $raw | ConvertFrom-Json } catch { $json = $null }

function Get-Val {
    param($Obj, [string[]]$Path, $Default)
    $cur = $Obj
    foreach ($p in $Path) {
        if ($null -eq $cur) { return $Default }
        $cur = $cur.$p
    }
    if ($null -eq $cur -or $cur -eq "") { return $Default }
    return $cur
}

function Get-DirName {
    param([string]$Path)
    if (-not $Path) { return "" }
    $parts = $Path -split '[\\/]' | Where-Object { $_ -ne "" }
    if ($parts.Count -gt 0) { return $parts[-1] }
    return $Path
}

$modelName  = Get-Val $json @('model', 'display_name') '?'
$modelId    = Get-Val $json @('model', 'id') ''
$inTok      = [double](Get-Val $json @('context_window', 'total_input_tokens') 0)
$cost       = [double](Get-Val $json @('cost', 'total_cost_usd') 0)
$added      = [int](Get-Val $json @('cost', 'total_lines_added') 0)
$removed    = [int](Get-Val $json @('cost', 'total_lines_removed') 0)
$fivePct    = [double](Get-Val $json @('rate_limits', 'five_hour', 'used_percentage') -1)
$fiveReset  = [int64](Get-Val $json @('rate_limits', 'five_hour', 'resets_at') 0)
$weekPct    = [double](Get-Val $json @('rate_limits', 'seven_day', 'used_percentage') -1)
$weekReset  = [int64](Get-Val $json @('rate_limits', 'seven_day', 'resets_at') 0)
$branch     = Get-Val $json @('workspace', 'git_worktree') ''
$cwd        = Get-Val $json @('workspace', 'current_dir') $null
if (-not $cwd) { $cwd = Get-Val $json @('cwd') '' }
$dir        = Get-DirName $cwd
$effort     = Get-Val $json @('effort', 'level') ''
$transcript = Get-Val $json @('transcript_path') ''

# Custom practical context limits — Haiku 150k, Sonnet/Opus 700k.
$ctxSize = if ($modelId -like '*haiku*') { 150000 } else { 700000 }
$ctxPct = 0
if ($inTok -gt 0) {
    $ctxPct = [Math]::Floor(($inTok * 100.0) / $ctxSize)
    if ($ctxPct -gt 100) { $ctxPct = 100 }
}

# --- ANSI primitives ---------------------------------------------------------
$ESC = [char]27
${R} = "${ESC}[0m"; ${B} = "${ESC}[1m"; ${DIM} = "${ESC}[2m"; ${GREY} = "${ESC}[90m"

${MODEL_CLR}  = "${ESC}[38;2;0;110;0m"
${USER_CLR}   = "${ESC}[38;2;110;150;200m"
${HOST_CLR}   = "${ESC}[38;2;160;140;210m"
${DIR_CLR}    = "${ESC}[38;2;194;153;64m"
${BAR_FILL}   = "${ESC}[38;2;81;181;101m"
${BAR_EMPTY}  = "${ESC}[38;2;245;230;190m"
${WARN_CLR}   = "${ESC}[38;2;194;153;64m"
${DANGER_CLR} = "${ESC}[38;2;200;50;50m"

${SEP} = "  ${GREY}│${R}  "

function Format-Tokens {
    param([double]$N)
    if ($N -ge 1000000) { return "{0:N1}M" -f ($N / 1000000) }
    elseif ($N -ge 1000) { return "{0:N0}k" -f ($N / 1000) }
    else { return "$([int]$N)" }
}

function Format-Cost { param([double]$C) return "{0:N3}" -f $C }

function Format-Secs {
    param([int]$S)
    $h = [int][Math]::Floor($S / 3600); $m = [int][Math]::Floor(($S % 3600) / 60); $sec = $S % 60
    if ($h -gt 0) { return "{0}h {1:D2}m" -f $h, $m }
    elseif ($m -gt 0) { return "{0}m {1:D2}s" -f $m, $sec }
    else { return "${S}s" }
}

function Format-ResetIn {
    param([int64]$Target)
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $diff = $Target - $now
    if ($diff -lt 0) { $diff = 0 }
    $days = [int][Math]::Floor($diff / 86400); $h = [int][Math]::Floor(($diff % 86400) / 3600); $m = [int][Math]::Floor(($diff % 3600) / 60)
    if ($days -gt 0) { return "{0}d {1}h" -f $days, $h }
    elseif ($h -gt 0) { return "{0}h {1:D2}m" -f $h, $m }
    else { return "${m}m" }
}

function Get-LimitColor {
    param($Pct)
    $p = [double]$Pct
    if ($p -ge 80) { return ${DANGER_CLR} }
    elseif ($p -ge 50) { return ${WARN_CLR} }
    else { return ${BAR_FILL} }
}

function New-ProgressBar {
    param([double]$Pct, [int]$Width, [string]$FillClr, [string]$EmptyClr)
    if ($Pct -gt 100) { $Pct = 100 }
    $filled = [int][Math]::Floor($Pct * $Width / 100)
    if ($Pct -gt 0 -and $filled -eq 0) { $filled = 1 }
    $empty = $Width - $filled
    return $FillClr + ('█' * $filled) + $EmptyClr + ('░' * $empty) + ${R}
}

# --- Wall-clock session timer -------------------------------------------------
# NTFS preserves genuine file-creation time, so this is exact on Windows.
$wallSecs = 0
if ($transcript -and (Test-Path $transcript)) {
    try {
        $created = (Get-Item $transcript).CreationTimeUtc
        $wallSecs = [int]([DateTimeOffset]::UtcNow - [DateTimeOffset]::new($created)).TotalSeconds
        if ($wallSecs -lt 0) { $wallSecs = 0 }
    } catch { $wallSecs = 0 }
}

# --- Model icon ----------------------------------------------------------------
$mdlIcon = switch -Wildcard ($modelId) {
    '*opus*'   { '◆'; break }
    '*sonnet*' { '◈'; break }
    '*haiku*'  { '◇'; break }
    default    { '🦊' }
}

# --- Device model + username (cached — hardware queries are slow) --------------
$cacheDir  = Join-Path $HOME ".claude"
$cacheFile = Join-Path $cacheDir ".statusline-device-cache"
$userName  = if ($env:USERNAME) { $env:USERNAME } elseif ($env:USER) { $env:USER } else { "" }

$deviceModel = ""
if (Test-Path $cacheFile) {
    try { $deviceModel = (Get-Content $cacheFile -Raw -ErrorAction Stop).Trim() } catch { $deviceModel = "" }
}
if (-not $deviceModel) {
    try { $deviceModel = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).Model } catch { $deviceModel = "" }
    if ($deviceModel) {
        try {
            New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
            Set-Content -Path $cacheFile -Value $deviceModel -NoNewline
        } catch { }
    }
}

# --- System stats: CPU / RAM / GPU / power (pi-style, 10s TTL cache) ---------
# One-shot script: expensive probes run only when the cache is stale, then
# persist for 10 seconds. Missing data is omitted gracefully.
$sysCache   = Join-Path $cacheDir ".statusline-sys-cache"
$sysTtl     = 10
$nowSecs    = [int][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

$sysCpu = ""; $sysRam = ""; $sysGpu = ""; $sysW = ""; $sysVram = ""
if (Test-Path $sysCache) {
    try {
        $fields = (Get-Content $sysCache -Raw -ErrorAction Stop).Trim() -split '\|'
        if ($fields.Count -ge 6 -and $fields[0] -match '^\d+$' -and ([int64]$fields[0] -gt ($nowSecs - $sysTtl))) {
            $sysCpu = $fields[1]; $sysRam = $fields[2]; $sysGpu = $fields[3]; $sysW = $fields[4]; $sysVram = $fields[5]
        }
    } catch { }
}

if (-not $sysCpu -and -not $sysRam -and -not $sysGpu -and -not $sysW -and -not $sysVram) {
    # CPU %: prefer a live counter sample; fall back to the CIM load percentage
    try {
        $sample = (Get-Counter '\Processor(_Total)\% Processor Time' -MaxSamples 1 -ErrorAction Stop).CounterSamples[0].CookedValue
        $pct = [int][Math]::Round($sample)
        if ($pct -ge 0 -and $pct -le 100) { $sysCpu = "$pct" }
    } catch {
        try {
            $load = (Get-CimInstance Win32_Processor -ErrorAction Stop |
                Measure-Object -Property LoadPercentage -Average -Maximum).Average
            if ($null -ne $load -and $load -ge 0 -and $load -le 100) { $sysCpu = "$([int][Math]::Round($load))" }
        } catch { }
    }

    # RAM %
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $totalK = [double]$os.TotalVisibleMemorySize
        $freeK  = [double]$os.FreePhysicalMemory
        if ($totalK -gt 0) {
            $pct = [int][Math]::Round(($totalK - $freeK) * 100.0 / $totalK)
            if ($pct -ge 0 -and $pct -le 100) { $sysRam = "$pct" }
        }
    } catch { }

    # GPU: utilization / power / VRAM — only probed when nvidia-smi exists
    if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
        try {
            $gpuOut = (& nvidia-smi --query-gpu=utilization.gpu,power.draw,memory.used,memory.total `
                       --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
            if ($gpuOut) {
                $f = ($gpuOut -split ',') | ForEach-Object { $_.Trim() }
                $gPct = 0.0
                if ([double]::TryParse($f[0], [ref]$gPct) -and $gPct -ge 0 -and $gPct -le 100) {
                    $sysGpu = "$([int][Math]::Round($gPct))"
                    $watts = 0.0
                    if ($f.Count -ge 2 -and [double]::TryParse($f[1], [ref]$watts) -and $watts -ge 0) {
                        $sysW = "$([int][Math]::Round($watts))"
                    }
                    $vu = 0.0; $vt = 0.0
                    if ($f.Count -ge 4 -and [double]::TryParse($f[2], [ref]$vu) -and `
                        [double]::TryParse($f[3], [ref]$vt) -and $vt -gt 0) {
                        $sysVram = "{0:0}/{1:0.1}/{2:0.1}" -f [Math]::Round($vu * 100 / $vt), ($vu / 1024), ($vt / 1024)
                    }
                }
            }
        } catch { }
    }

    # Persist (even when empty, so unavailable probes are not retried each render)
    try {
        New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
        Set-Content -Path $sysCache -Value "$nowSecs|$sysCpu|$sysRam|$sysGpu|$sysW|$sysVram" -NoNewline
    } catch { }
}

# ─── LINE 1 ─ Model :effort │ 🍱 Project │ ⛩️ device │ 👨🏻‍💻 user │ ⎇ Branch │ ✏️ +add/−rm ─
$L1 = "${MODEL_CLR}${B}${mdlIcon} ${modelName}${R}"
if ($effort) { $L1 += " ${GREY}:${effort}${R}" }
if ($dir) { $L1 += "${SEP}${DIR_CLR}${B}🍱 ${dir}${R}" }
if ($deviceModel) { $L1 += "${SEP}${HOST_CLR}⛩️ ${deviceModel}${R}" }
if ($userName) { $L1 += "${SEP}${USER_CLR}👨🏻‍💻 ${userName}${R}" }
if ($branch) { $L1 += "  ${GREY}⎇${R}  ${DIR_CLR}${branch}${R}" }
if ($added -gt 0 -or $removed -gt 0) {
    $L1 += "${SEP}${GREY}✏️${R}  ${BAR_FILL}+${added}${R}${GREY} / ${R}${DANGER_CLR}−${removed}${R}"
}

# ─── LINE 2 ─ Context window progress bar ─────────────────────────────────────
$ctxBar = New-ProgressBar $ctxPct 24 ${BAR_FILL} ${BAR_EMPTY}
$L2 = "${GREY}🗻 Context  ${R}${ctxBar}  ${BAR_FILL}${B}${ctxPct}%${R}  ${DIM}$(Format-Tokens $inTok) / $(Format-Tokens $ctxSize) tokens${R}"

# ─── LINE 3 ─ Timer   Cost ───────────────────────────────────────────────────
$L3 = "${GREY}🍵${R}  $(Format-Secs $wallSecs)   ${GREY}💰 `$${R}$(Format-Cost $cost)"

# ─── LINE 5 ─ System metrics: CPU │ RAM │ GPU │ VRAM │ power (pi style) ───────
$L5 = ""
if ($sysCpu) { $L5 += "${GREY}🍙 CPU ${R}${sysCpu}%" }
if ($sysRam) { $L5 += "${SEP}${GREY}🧠 RAM ${R}${sysRam}%" }
if ($sysGpu) {
    $gpuBar = New-ProgressBar $sysGpu 10 ${GREY} ${BAR_EMPTY}
    $L5 += "${SEP}${GREY}🔥 GPU ${R}${gpuBar} ${sysGpu}%"
}
if ($sysVram) {
    $vParts = $sysVram -split '/'
    if ($vParts.Count -ge 3) { $L5 += "${SEP}${GREY}🎮 VRAM ${R}$($vParts[0])% ${DIM}$($vParts[1])/$($vParts[2])G${R}" }
}
if ($sysW) { $L5 += "${SEP}${GREY}⚡ ${R}${sysW}W" }

# ─── LINE 4 ─ Rate limits side-by-side ────────────────────────────────────────
$L4 = ""
if ($fivePct -ne -1 -or $weekPct -ne -1) {
    if ($fivePct -ne -1) {
        $fc = Get-LimitColor $fivePct
        $fiveBar = New-ProgressBar $fivePct 16 $fc ${BAR_EMPTY}
        $L4 = "${GREY}🏮 5h      ${R}${fiveBar}  ${fc}${B}$([int]$fivePct)%${R}  ${DIM}⏳ $(Format-ResetIn $fiveReset)${R}"
    }
    if ($weekPct -ne -1) {
        $wc = Get-LimitColor $weekPct
        $weekBar = New-ProgressBar $weekPct 16 $wc ${BAR_EMPTY}
        $wk = "${GREY}🎏 Wk     ${R}${weekBar}  ${wc}${B}$([int]$weekPct)%${R}  ${DIM}⏳ $(Format-ResetIn $weekReset)${R}"
        if ($L4) { $L4 += "   ${GREY}│${R}   $wk" } else { $L4 = $wk }
    }
}

# --- Output --------------------------------------------------------------------
Write-Output $L1
Write-Output $L2
Write-Output $L3
if ($L4) { Write-Output $L4 }
if ($L5) { Write-Output $L5 }
