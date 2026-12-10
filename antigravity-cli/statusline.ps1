# Antigravity CLI status line — Windows-native port (PowerShell / pwsh).
# Ported from https://github.com/khmer-ai/coding-agents-statusline (antigravity-cli/statusline.sh).
# Reads session JSON on stdin.
# Line 3 also carries pi-style system stats (CPU / RAM / GPU / power) — cached
# for 10s, omitted gracefully when unavailable.

[Console]::InputEncoding  = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

$tickMode = $false
$argIdx = 0
if ($args.Count -ge 1 -and $args[0] -eq '--tick') {
    $tickMode = $true
    $argIdx = 1
    while ($argIdx -lt $args.Count) {
        switch ($args[$argIdx]) {
            '--pid'  { $argIdx++; $tickOwner = $args[$argIdx] }
            '--json' { $argIdx++; $tickJsonPath = $args[$argIdx] }
        }
        $argIdx++
    }
}

# Watcher-driven render pass: the live-redraw watcher sets AGY_TICK_RENDER=1 in
# its environment, and its render children receive the saved payload path as the
# sole positional argument. These must never block on stdin — they read the
# payload from the file and must never spawn another watcher (spawn guard below).
$tickRenderPass = $false
if ($env:AGY_TICK_RENDER -and -not $tickMode -and $args.Count -ge 1) {
    $argPath = [string]$args[0]
    if ($argPath -and -not $argPath.StartsWith('-') -and (Test-Path -LiteralPath $argPath -PathType Leaf)) {
        $tickRenderPass = $true
        $tickJsonPath = $argPath
    }
}

# Read stdin only for agy-driven runs; tick/render-pass processes have no stdin
# payload (and would block forever reading the inherited console).
$raw = ''
if (-not $tickMode -and -not $tickRenderPass) { $raw = [Console]::In.ReadToEnd() }
$json = $null
if (($tickMode -or $tickRenderPass) -and $tickJsonPath -and (Test-Path -LiteralPath $tickJsonPath)) {
    try { $raw = Get-Content -LiteralPath $tickJsonPath -Raw -Encoding UTF8 } catch { $raw = '' }
}
if ($raw -and $raw.Trim()) {
    try { $json = $raw | ConvertFrom-Json } catch { $json = $null }
}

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

$modelObj = Get-Val $json @('model') $null
$ctxObj   = Get-Val $json @('context_window') $null
$costObj  = Get-Val $json @('cost') $null
$rlObj    = Get-Val $json @('rate_limits') $null
$quotaObj = Get-Val $json @('quota') $null
$wsObj    = Get-Val $json @('workspace') $null
$vcsObj   = Get-Val $json @('vcs') $null

$modelName = Get-Val $modelObj @('display_name') '?'
# Strip a trailing effort suffix already embedded in the display name, e.g.
# "Gemini 4 Hydrogen (Medium)" -> "Gemini 4 Hydrogen" (the :effort tag is added below).
if ($modelName -match '^(.*?)\s*\((Medium|Low|High|Minimal|Thinking|minimal|low|high|medium|thinking)\)\s*$') {
    $modelName = $Matches[1].Trim()
}
$modelId   = [string](Get-Val $modelObj @('id') '')
$inTok     = [double](Get-Val $ctxObj @('total_input_tokens') 0)
$ctxWin    = [double](Get-Val $ctxObj @('context_window_size') 1048576)
if ($ctxWin -le 0) { $ctxWin = 1048576 }

$costVal = Get-Val $costObj @('total_cost_usd') $null
if ($null -eq $costVal) { $costVal = Get-Val $costObj @('total_usd') 0 }
$cost = [double]$costVal

$added   = [int](Get-Val $costObj @('total_lines_added') 0)
$removed = [int](Get-Val $costObj @('total_lines_removed') 0)

$cwd = Get-Val $wsObj @('current_dir') $null
if (-not $cwd) { $cwd = Get-Val $json @('cwd') '' }
$targetDir = if ($cwd) { $cwd } else { (Get-Location).Path }
$dir = Get-DirName $targetDir

# --- Rate limits / Quota (Claude Code & Antigravity) -------------------------
$nowEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

$fivePct   = [double](Get-Val $rlObj @('five_hour', 'used_percentage') -1)
$fiveReset = [int64](Get-Val $rlObj @('five_hour', 'resets_at') 0)
if ($fivePct -eq -1 -and $null -ne $quotaObj) {
    $mLower = $modelId.ToLowerInvariant()
    $q5 = if ($mLower -like '*claude*' -or $mLower -like '*3p*') {
        $q = Get-Val $quotaObj @('3p-5h') $null
        if ($null -eq $q) { Get-Val $quotaObj @('gemini-5h') $null } else { $q }
    } else {
        $q = Get-Val $quotaObj @('gemini-5h') $null
        if ($null -eq $q) { Get-Val $quotaObj @('3p-5h') $null } else { $q }
    }
    if ($null -ne $q5) {
        $rem = Get-Val $q5 @('remaining_fraction') $null
        if ($null -ne $rem) {
            $fivePct = [Math]::Round((1.0 - [double]$rem) * 100.0, 1)
        }
        $resetSecs = [int64](Get-Val $q5 @('reset_in_seconds') 0)
        if ($resetSecs -gt 0) { $fiveReset = $nowEpoch + $resetSecs }
    }
}

$weekPct   = [double](Get-Val $rlObj @('seven_day', 'used_percentage') -1)
$weekReset = [int64](Get-Val $rlObj @('seven_day', 'resets_at') 0)
if ($weekPct -eq -1 -and $null -ne $quotaObj) {
    $mLower = $modelId.ToLowerInvariant()
    $qw = if ($mLower -like '*claude*' -or $mLower -like '*3p*') {
        $q = Get-Val $quotaObj @('3p-weekly') $null
        if ($null -eq $q) { Get-Val $quotaObj @('gemini-weekly') $null } else { $q }
    } else {
        $q = Get-Val $quotaObj @('gemini-weekly') $null
        if ($null -eq $q) { Get-Val $quotaObj @('3p-weekly') $null } else { $q }
    }
    if ($null -ne $qw) {
        $rem = Get-Val $qw @('remaining_fraction') $null
        if ($null -ne $rem) {
            $weekPct = [Math]::Round((1.0 - [double]$rem) * 100.0, 1)
        }
        $resetSecs = [int64](Get-Val $qw @('reset_in_seconds') 0)
        if ($resetSecs -gt 0) { $weekReset = $nowEpoch + $resetSecs }
    }
}

# --- Effort level ------------------------------------------------------------
$effort = Get-Val $modelObj @('effort') ''
if (-not $effort) {
    $effortRaw = Get-Val $json @('effort') $null
    if ($effortRaw -is [string]) {
        $effort = $effortRaw
    } elseif ($null -ne $effortRaw) {
        $effort = Get-Val $effortRaw @('level') ''
    }
}

# --- Git branch & diff stats -------------------------------------------------
$branch = Get-Val $wsObj @('git_worktree') ''
if (-not $branch) { $branch = Get-Val $wsObj @('branch') '' }
if (-not $branch) { $branch = Get-Val $vcsObj @('branch') '' }

if (-not $branch -and $targetDir -and (Test-Path $targetDir)) {
    try {
        $bOut = & git -C $targetDir rev-parse --abbrev-ref HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and $bOut) {
            $b = $bOut.Trim()
            if ($b -ne 'HEAD') { $branch = $b }
        }
    } catch { }
}

if ($added -eq 0 -and $removed -eq 0 -and $targetDir -and (Test-Path $targetDir)) {
    try {
        $diffLines = & git -C $targetDir diff --numstat HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and $diffLines) {
            foreach ($line in $diffLines) {
                $parts = $line -split '\s+'
                if ($parts.Count -ge 2 -and $parts[0] -match '^\d+$' -and $parts[1] -match '^\d+$') {
                    $added += [int]$parts[0]
                    $removed += [int]$parts[1]
                }
            }
        }
    } catch { }
}

# --- Transcript path resolution ----------------------------------------------
$transcript = [string](Get-Val $json @('transcript_path') '')
if (-not $transcript -or -not (Test-Path $transcript)) {
    $convId = Get-Val $json @('conversation_id') ''
    if (-not $convId) { $convId = Get-Val $json @('session_id') '' }
    if (-not $convId) { $convId = Get-Val $json @('cascade_id') '' }
    if ($convId) {
        $alt = Join-Path $HOME ".gemini\antigravity-cli\brain\$convId\.system_generated\logs\transcript.jsonl"
        if (Test-Path $alt) { $transcript = $alt }
    }
}
if (-not $transcript -or -not (Test-Path $transcript)) {
    $brainDir = Join-Path $HOME ".gemini\antigravity-cli\brain"
    if (Test-Path $brainDir) {
        try {
            $latest = Get-ChildItem -Path $brainDir -Directory -ErrorAction SilentlyContinue |
                ForEach-Object { Join-Path $_.FullName ".system_generated\logs\transcript.jsonl" } |
                Where-Object { Test-Path $_ } |
                ForEach-Object { Get-Item $_ } |
                Sort-Object LastWriteTimeUtc -Descending |
                Select-Object -First 1
            if ($latest) { $transcript = $latest.FullName }
        } catch { }
    }
}

# --- Context window size budget ----------------------------------------------
$mLowerId = $modelId.ToLowerInvariant()
$ctxSize = if ($mLowerId -like '*haiku*') {
    150000
} elseif ($mLowerId -like '*sonnet*' -or $mLowerId -like '*opus*') {
    700000
} else {
    $ctxWin
}

$ctxPct = 0
if ($inTok -gt 0 -and $ctxSize -gt 0) {
    $ctxPct = [int][Math]::Floor(($inTok * 100.0) / $ctxSize)
    if ($ctxPct -gt 100) { $ctxPct = 100 }
}

# --- ANSI primitives ---------------------------------------------------------
$ESC = [char]27
$R   = "${ESC}[0m"; $B = "${ESC}[1m"; $DIM = "${ESC}[2m"; $GREY = "${ESC}[90m"

# Brand palette — 24-bit ANSI foreground
$MODEL_CLR  = "${ESC}[38;2;0;110;0m"      # #006E00  dark green     model name
$USER_CLR   = "${ESC}[38;2;110;150;200m"  # #6E96C8  soft blue      username
$HOST_CLR   = "${ESC}[38;2;160;140;210m"  # #A08CD2  soft lavender  device / hostname
$DIR_CLR    = "${ESC}[38;2;194;153;64m"   # #C29940  warm gold      project / branch
$BAR_FILL   = "${ESC}[38;2;81;181;101m"   # #51B565  medium green   bar fill, %, added lines
$BAR_EMPTY  = "${ESC}[38;2;245;230;190m"  # #F5E6BE  cream          bar ░ slots
$WARN_CLR   = "${ESC}[38;2;194;153;64m"   # #C29940  gold           50–79% warning
$DANGER_CLR = "${ESC}[38;2;200;50;50m"    # #C83232  warm red       >=80% / removed lines

$SEP = "  ${GREY}│${R}  "

function Format-Tokens {
    param([double]$N)
    if ($N -ge 1000000) { return ("{0:0.0}M" -f ($N / 1000000.0)) }
    elseif ($N -ge 1000) { return ("{0:0.1}k" -f ($N / 1000.0)) }
    else { return "$([int]$N)" }
}

function Format-Cost {
    param([double]$C)
    return ("{0:0.000}" -f $C)
}

function Format-Secs {
    param([int]$S)
    $h = [int][Math]::Floor($S / 3600)
    $m = [int][Math]::Floor(($S % 3600) / 60)
    $sec = $S % 60
    if ($h -gt 0) { return ("{0}h {1:D2}m" -f $h, $m) }
    elseif ($m -gt 0) { return ("{0}m {1:D2}s" -f $m, $sec) }
    else { return "${sec}s" }
}

function Format-ResetIn {
    param([int64]$Target)
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $diff = $Target - $now
    if ($diff -lt 0) { $diff = 0 }
    $days = [int][Math]::Floor($diff / 86400)
    $h    = [int][Math]::Floor(($diff % 86400) / 3600)
    $m    = [int][Math]::Floor(($diff % 3600) / 60)
    if ($days -gt 0) { return ("{0}d {1}h" -f $days, $h) }
    elseif ($h -gt 0) { return ("{0}h {1:D2}m" -f $h, $m) }
    elseif ($diff -gt 0) { return ("{0}m {1:D2}s" -f $m, ($diff % 60)) }
    else { return '0s' }
}

function Get-LimitColor {
    param([double]$Pct)
    if ($Pct -ge 80) { return $DANGER_CLR }
    elseif ($Pct -ge 50) { return $WARN_CLR }
    else { return $BAR_FILL }
}

function New-ProgressBar {
    param([double]$Pct, [int]$Width, [string]$FillClr, [string]$EmptyClr)
    $p = [int][Math]::Floor($Pct)
    if ($p -gt 100) { $p = 100 }
    if ($p -lt 0) { $p = 0 }
    $filled = [int][Math]::Floor($p * $Width / 100)
    if ($p -gt 0 -and $filled -eq 0) { $filled = 1 }
    $empty = $Width - $filled
    return $FillClr + ('▓' * $filled) + $EmptyClr + ('░' * $empty) + $R
}

# ANSI-aware line truncation to $Width visible columns (pi-style truncateToWidth).
# Escape sequences are preserved but not counted; a reset is appended if cut.
# Width 0 (unknown) means no truncation.
function Format-LineWidth {
    param([string]$Line, [int]$Width)
    if ($Width -le 0) { return $Line }
    $sb = [System.Text.StringBuilder]::new()
    $vis = 0; $i = 0; $n = $Line.Length
    while ($i -lt $n) {
        if ($Line[$i] -eq [char]27) {
            $j = $i
            while ($j -lt $n -and $Line[$j] -ne 'm') { $j++ }
            [void]$sb.Append($Line.Substring($i, [Math]::Min($j - $i + 1, $n - $i)))  # keep codes past cutoff
            $i = $j + 1
            continue
        }
        # surrogate pairs (emoji) count as one column
        if ([char]::IsHighSurrogate($Line[$i]) -and ($i + 1) -lt $n -and [char]::IsLowSurrogate($Line[$i + 1])) {
            if ($vis -lt $Width) { [void]$sb.Append($Line, $i, 2); $vis++ }
            $i += 2
            continue
        }
        if ($vis -lt $Width) { [void]$sb.Append($Line[$i]); $vis++ }
        $i++
    }
    if ($vis -gt $Width) { [void]$sb.Append($R) }
    return $sb.ToString()
}

# --- Wall-clock session timer ------------------------------------------------
$wallSecs = 0
if ($transcript -and (Test-Path $transcript)) {
    try {
        $created = (Get-Item $transcript).CreationTimeUtc
        $wallSecs = [int]([DateTimeOffset]::UtcNow - [DateTimeOffset]::new($created)).TotalSeconds
        if ($wallSecs -lt 0) { $wallSecs = 0 }
    } catch { $wallSecs = 0 }
}

# --- Model icon (pi style: fox for Gemini, Claude glyphs for Claude) ---------
$mdlIcon = switch -Wildcard ($mLowerId) {
    '*opus*'   { '◆'; break }
    '*sonnet*' { '◈'; break }
    '*haiku*'  { '◇'; break }
    '*gemini*' { '🦊'; break }
    default    { '🦊' }
}

# --- System stats: CPU / RAM / GPU / power (pi-style, 10s TTL cache) ---------
# One-shot script: expensive probes run only when the cache is stale, then
# persist for 10 seconds. Missing data is omitted gracefully.
$cacheDir0  = Join-Path $HOME ".gemini\antigravity-cli"
$sysCache   = Join-Path $cacheDir0 ".statusline-sys-cache"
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
        New-Item -ItemType Directory -Force -Path $cacheDir0 | Out-Null
        Set-Content -Path $sysCache -Value "$nowSecs|$sysCpu|$sysRam|$sysGpu|$sysW|$sysVram" -NoNewline
    } catch { }
}

# --- Device model + username (cached — hardware queries are slow) ------------
$cacheDir  = $cacheDir0
$cacheFile = Join-Path $cacheDir ".statusline-device-cache"
$userName  = if ($env:USERNAME) { $env:USERNAME } elseif ($env:USER) { $env:USER } else { "" }

$deviceModel = ""
if (Test-Path $cacheFile) {
    try { $deviceModel = (Get-Content $cacheFile -Raw -ErrorAction Stop).Trim() } catch { $deviceModel = "" }
}
if (-not $deviceModel) {
    try { $deviceModel = ((Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).Model).Trim() } catch { $deviceModel = "" }
    if (-not $deviceModel) {
        $deviceModel = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [System.Net.Dns]::GetHostName() }
    }
    if ($deviceModel) {
        try {
            New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
            Set-Content -Path $cacheFile -Value $deviceModel -NoNewline
        } catch { }
    }
}

# ─── LINE 1 ─ Model :effort │ 🍱 Project │ ⛩️ device │ 👨🏻‍💻 user │ ⎇ Branch │ ✏️ +add/−rm ─
$L1 = "${MODEL_CLR}${B}${mdlIcon} ${modelName}${R}"
if ($effort)      { $L1 += " ${GREY}:${effort}${R}" }
if ($dir)         { $L1 += "${SEP}${DIR_CLR}${B}🍱 ${dir}${R}" }
if ($deviceModel) { $L1 += "${SEP}${HOST_CLR}⛩️ ${deviceModel}${R}" }
if ($userName)    { $L1 += "${SEP}${USER_CLR}👨🏻‍💻 ${userName}${R}" }
if ($branch)      { $L1 += "  ${GREY}⎇${R}  ${DIR_CLR}${branch}${R}" }
if ($added -gt 0 -or $removed -gt 0) {
    $L1 += "${SEP}${GREY}✏️${R}  ${BAR_FILL}+${added}${R}${GREY} / ${R}${DANGER_CLR}−${removed}${R}"
}

# ─── LINE 2 ─ Context window progress bar (traffic-light, pi-style) ────────────
$ctxClr = Get-LimitColor $ctxPct
$ctxBar = New-ProgressBar $ctxPct 24 $ctxClr $BAR_EMPTY
$L2 = "${GREY}🗻 Context  ${R}${ctxBar}  ${ctxClr}${B}${ctxPct}%${R}  ${DIM}$(Format-Tokens $inTok) / $(Format-Tokens $ctxSize) tokens${R}"

# ─── LINE 3 ─ Timer │ Cost ─────────────────────────────────────────────────────────
$L3 = "${GREY}🍵 ${R}$(Format-Secs $wallSecs)   ${GREY}💰 `$${R}$(Format-Cost $cost)"

# ─── LINE 5 ─ System metrics: CPU │ RAM │ GPU │ VRAM │ power (pi style) ───────
$L5 = ""
if ($sysCpu) { $L5 += "${GREY}🍙 CPU ${R}${sysCpu}%" }
if ($sysRam) { $L5 += "${SEP}${GREY}🧠 RAM ${R}${sysRam}%" }
if ($sysGpu) {
    $gpuBar = New-ProgressBar $sysGpu 10 $GREY $BAR_EMPTY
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
        $fiveBar = New-ProgressBar $fivePct 16 $fc $BAR_EMPTY
        $L4 = "${GREY}🏮 5h      ${R}${fiveBar}  ${fc}${B}$([int][Math]::Floor($fivePct))%${R}  ${DIM}⟳ $(Format-ResetIn $fiveReset)${R}"
    }
    if ($weekPct -ne -1) {
        $wc = Get-LimitColor $weekPct
        $weekBar = New-ProgressBar $weekPct 16 $wc $BAR_EMPTY
        $wk = "${GREY}🎏 Wk     ${R}${weekBar}  ${wc}${B}$([int][Math]::Floor($weekPct))%${R}  ${DIM}⟳ $(Format-ResetIn $weekReset)${R}"
        if ($L4) { $L4 += "   ${GREY}│${R}   $wk" } else { $L4 = $wk }
    }
}

# --- Output (truncated to the console width, pi-style) ------------------------
$termWidth = 0
try { $termWidth = [Console]::WindowWidth } catch { $termWidth = 0 }   # throws when redirected

# The --tick watcher shares agy's console (see Live redraw below), so it must not
# print here — only its render children produce visible output, captured via $out.
if (-not $tickMode) {
    Write-Output (Format-LineWidth $L1 $termWidth)
    Write-Output (Format-LineWidth $L2 $termWidth)
    Write-Output (Format-LineWidth $L3 $termWidth)
    if ($L4) { Write-Output (Format-LineWidth $L4 $termWidth) }
    if ($L5) { Write-Output (Format-LineWidth $L5 $termWidth) }
}

# --- Live redraw -------------------------------------------------------------
# agy only refreshes the statusline on agent events, so countdowns freeze during
# long generations. When a quota reset is near (or already inside the hour),
# launch a watcher (this script in --tick mode) that redraws the statusline in
# place every 30s using a saved copy of the session payload. Parity points with
# the bash sibling (statusline.sh, 'Live redraw'):
#
# - OWNER TOKEN: the spawner writes its own $PID to watcher.pid AFTER launching
#   the watcher. The watcher never writes the pidfile; it exits as soon as the
#   pidfile no longer holds its --pid token, so a newer run supersedes an older
#   watcher. (The watcher is detached, so a parent-PID check would be useless.)
# - RENDER GUARD: the watcher sets AGY_TICK_RENDER=1 in its environment, so its
#   render children never spawn another watcher — no respawn loop.
# - CONSOLE: the watcher is launched with -NoNewWindow so it inherits agy's
#   console; its Write-Host ESC[s redraws then draw on the same terminal where
#   agy renders the statusline.
if (-not $tickMode) {
    $nowTick = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $nearReset = $false
    foreach ($rt in @($fiveReset, $weekReset)) {
        if ($rt -gt 0 -and ($rt - $nowTick) -gt 0 -and ($rt - $nowTick) -lt 3600) { $nearReset = $true }
    }
    # $termWidth > 0 means this run has an attached console ([Console]::WindowWidth
    # throws without one) — the watcher's redraws would have a visible target.
    # This mirrors the bash sibling's [ -t 1 ] precondition.
    if ($nearReset -and $raw -and -not $env:AGY_TICK_RENDER -and $termWidth -gt 0) {
        $tickDir = Join-Path $env:TEMP 'agy-statusline'
        if (-not (Test-Path -LiteralPath $tickDir)) { New-Item -ItemType Directory -Path $tickDir -Force | Out-Null }
        $tickJson    = Join-Path $tickDir 'payload.json'
        $tickPidFile = Join-Path $tickDir 'watcher.pid'
        try {
            Set-Content -LiteralPath $tickJson -Value $raw -NoNewline -Encoding UTF8
            $pwshExe = (Get-Process -Id $PID).Path
            # Paths are quoted inline: Windows PowerShell 5.1 joins -ArgumentList
            # array elements without quoting, breaking paths that contain spaces.
            $tickArgs = "-NoProfile -NonInteractive -File `"$PSCommandPath`" --tick --pid $PID --json `"$tickJson`""
            Start-Process -FilePath $pwshExe -ArgumentList $tickArgs -NoNewWindow
            # Owner token, written AFTER the launch (the watcher's first check is
            # 30s later): the watcher exits once this file stops holding "$PID".
            Set-Content -LiteralPath $tickPidFile -Value "$PID" -NoNewline
        } catch { }
    }
    return
}

# ─── Watcher loop (--tick) ────────────────────────────────────────────────────
# Only the long-lived watcher (--tick) reaches here; AGY_TICK_RENDER render
# passes are non-tick and returned above, so renders can never respawn watchers.
if (-not $tickOwner) { return }   # no owner token → supersede check impossible
$env:AGY_TICK_RENDER = '1'        # inherited by render children → they never spawn
try {
    $tickPidFile2 = Join-Path (Join-Path $env:TEMP 'agy-statusline') 'watcher.pid'
    $prev = ''
    while ($true) {
        Start-Sleep -Seconds 30
        $ownerNow = ''
        if (Test-Path -LiteralPath $tickPidFile2) {
            $ownerNow = (Get-Content -LiteralPath $tickPidFile2 -Raw -ErrorAction Stop).Trim()
        }
        if ($ownerNow -ne $tickOwner) { break }                       # superseded by a newer run
        if (-not (Test-Path -LiteralPath $tickJsonPath)) { break }    # payload gone
        # Empty output means the render child failed (the script always prints
        # at least the model/context lines), so treat it as fatal.
        $out = & $PSCommandPath $tickJsonPath 2>$null
        if (-not $out) { break }
        $joined = ($out -join "`n")
        if ($joined -ne $prev) { Write-Host "`e[s$joined`e[u" -NoNewline; $prev = $joined }
        # Near-reset recheck: $fiveReset/$weekReset are absolute epoch seconds
        # from the saved payload snapshot — the same constants the bash watcher
        # receives once via AGY_TICK_FIVE/AGY_TICK_WEEK; only "now" is re-read
        # each iteration, so the countdown expiry is evaluated freshly.
        $near = $false
        foreach ($rt in @($fiveReset, $weekReset)) {
            if ($rt -gt 0) {
                $d = $rt - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                if ($d -gt 0 -and $d -lt 3600) { $near = $true }
            }
        }
        if (-not $near) { break }   # nothing left to tick
    }
    # Remove the payload only while it is still ours: a superseding run may
    # already be reusing the same path for its own watcher.
    if ($tickJsonPath) {
        try {
            $ownerAtExit = ''
            if (Test-Path -LiteralPath $tickPidFile2) {
                $ownerAtExit = (Get-Content -LiteralPath $tickPidFile2 -Raw -ErrorAction Stop).Trim()
            }
            if ($ownerAtExit -eq $tickOwner) {
                Remove-Item -LiteralPath $tickJsonPath -ErrorAction SilentlyContinue
            }
        } catch { }
    }
} catch { }
return
