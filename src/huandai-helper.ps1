param(
    [switch]$TestOnly,
    [switch]$ProbeLiveScreen
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

# ============================================================
# 明日方舟：终末地「环带斗牌」DouZero 本地 AI 求解器 (V6 夺权贝叶斯 + 双校验补全版)
# - 严格顺时针出牌环：我(0) -> 左家(2) -> 右家(1) -> 我(0)
# - 开局顺时针两轮夺权阶段全识别（起始黄旗 + 抢夺上位/放弃气泡）+ 贝叶斯条件胜率求解
# - 规则牌型 + HUD余牌差双校验漏牌自动补全（根治 K K 漏成 K 等单张残缺）
# - 自动锁定 Endfield 游戏窗口客户区 + 持久缓冲复用 + 毫秒级帧差跳帧 + 橙红紧急倒计时支持
# - 全自动终局停机 & 新局自动重置 + 歌词式 2 行滚动出牌日志（可滚轮/展开回溯）
# ============================================================

$script:IsStandaloneExe = ($null -ne ('HuandaiAppHost' -as [type]))
$script:SourceDir = if ($PSScriptRoot) { $PSScriptRoot } else { [AppDomain]::CurrentDomain.BaseDirectory.TrimEnd('\') }
$script:ProjectRoot = if (-not $script:IsStandaloneExe -and (Split-Path $script:SourceDir -Leaf) -eq 'src') {
    Split-Path $script:SourceDir -Parent
} else {
    $script:SourceDir
}

if ($null -eq ('HuandaiVisionEngine' -as [type])) {
    Add-Type -Path @(
        (Join-Path $script:SourceDir 'HuandaiVision.cs'),
        (Join-Path $script:SourceDir 'DouDizhuAI.cs'),
        (Join-Path $script:SourceDir 'DouZeroPure.cs')
    ) -ReferencedAssemblies @('System.Drawing', 'System.Core', 'PresentationCore', 'WindowsBase')
}

if (-not $TestOnly) {
    [NativeOverlayHelper]::EnableDpiAwareness()
}

$script:Vision = New-Object HuandaiVisionEngine
$script:VisionWorker = New-Object AsyncVisionWorker $script:Vision
if ($script:IsStandaloneExe) {
    $script:DouZero = [DouZeroEngine]::FromEmbeddedResources()
} else {
    $modelDir = Join-Path $script:ProjectRoot 'models'
    if (-not (Test-Path $modelDir)) { $modelDir = Join-Path $script:SourceDir 'models' }
    $script:DouZero = New-Object DouZeroEngine $modelDir
}
$script:Ranks = @('大', '小', '2', 'A', 'K', 'Q', 'J', '10', '9', '8', '7', '6', '5', '4', '3')

# Keep desktop spotless when running as a standalone single-file EXE:
# store config.json & logs under %LocalAppData%\HuandaiCardSolver unless portable mode is active.
$script:DataDir = $script:ProjectRoot
if ($script:IsStandaloneExe) {
    $portableCfg = Join-Path $script:ProjectRoot 'config.json'
    if (-not (Test-Path $portableCfg) -and $env:HUANDAI_PORTABLE -ne '1') {
        $localApp = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
        if (-not [string]::IsNullOrWhiteSpace($localApp)) {
            $script:DataDir = Join-Path $localApp 'HuandaiCardSolver'
        }
    }
}
$script:ConfigFile = Join-Path $script:DataDir 'config.json'

function Convert-VisionRank {
    param([string]$VRank)
    if ($VRank -eq 'BIG') { return '大' }
    if ($VRank -eq 'SML') { return '小' }
    return $VRank
}

function Convert-MatchListToRanks {
    param($MatchList)
    $arr = New-Object System.Collections.Generic.List[string]
    if ($null -ne $MatchList) {
        foreach ($m in $MatchList) {
            $arr.Add((Convert-VisionRank -VRank $m.Rank))
        }
    }
    return $arr.ToArray()
}

function Get-RankSignature {
    param([string[]]$CardRanks)
    if ($null -eq $CardRanks -or $CardRanks.Count -eq 0) { return '' }
    $sorted = @($CardRanks | Sort-Object)
    return ($sorted -join ',')
}

function New-FullDeck54 {
    $d = @{}
    foreach ($r in $script:Ranks) {
        $d[$r] = if ($r -eq '大' -or $r -eq '小') { 1 } else { 4 }
    }
    return $d
}

function Convert-RemainingMapToCounts15 {
    param([hashtable]$RemMap)
    $arr = New-Object int[] 15
    foreach ($r in $script:Ranks) {
        $idx = [DouDizhuAI]::NameToIndex($r)
        if ($idx -ge 0) { $arr[$idx] = [int]$RemMap[$r] }
    }
    return $arr
}

function Get-UnplayedBottomCounts15 {
    $arr = New-Object int[] 15
    foreach ($item in $script:State.BottomCards) {
        if (-not $item.Played) {
            $idx = [DouDizhuAI]::NameToIndex($item.Rank)
            if ($idx -ge 0) { $arr[$idx]++ }
        }
    }
    return $arr
}

function Get-BoardAnalysis {
    param([hashtable]$Remaining)
    $totalRem = 0
    $possibleBombs = New-Object System.Collections.ArrayList
    $missingRanks = New-Object System.Collections.ArrayList

    foreach ($r in $script:Ranks) {
        $c = [int]$Remaining[$r]
        $totalRem += $c
        if ($r -ne '大' -and $r -ne '小') {
            if ($c -eq 4) { [void]$possibleBombs.Add($r) }
            elseif ($c -eq 0) { [void]$missingRanks.Add($r) }
        }
    }

    $bigJ = [int]$Remaining['大']
    $smallJ = [int]$Remaining['小']
    $rocketRisk = ($bigJ -eq 1 -and $smallJ -eq 1)

    $jokerStatus = if ($rocketRisk) {
        '⚠ 外面可能有王炸'
    } elseif ($bigJ -eq 1) {
        '外面剩：大王'
    } elseif ($smallJ -eq 1) {
        '外面剩：小王'
    } else {
        '双王已出/在手'
    }

    return [PSCustomObject]@{
        TotalRemaining = $totalRem
        BigJoker       = $bigJ
        SmallJoker     = $smallJ
        RocketRisk     = $rocketRisk
        JokerStatus    = $jokerStatus
        PossibleBombs  = @($possibleBombs)
        BombCount      = $possibleBombs.Count
        MissingRanks   = @($missingRanks)
    }
}

# ============================================================
# Application, Vision, Lifecycle & Lyric Play-Log State
# ============================================================
$primaryBounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
$script:LogEntries = New-Object 'System.Collections.ObjectModel.ObservableCollection[object]'

$script:State = @{
    Remaining       = (New-FullDeck54)
    BottomCards     = (New-Object System.Collections.ArrayList)
    BottomSigLocked = ''
    IsCollapsed     = $false
    IsLogExpanded   = $false
    IsTopmost       = $true
    AntiCapture     = $true
    OpacityVal      = 0.92
    WindowWidth     = 610.0

    # Window auto-lock & performance telemetry
    CaptureRect     = (New-Object System.Drawing.Rectangle($primaryBounds.X, $primaryBounds.Y, $primaryBounds.Width, $primaryBounds.Height))
    TargetLabel     = '全屏'
    GameMinimized   = $false
    WinProbeTick    = 0
    LastScanMs      = 0
    LastFrameStatic = $false

    # Lifecycle Phase: IDLE | BIDDING | PLAYING | GAME_OVER
    GamePhase        = 'IDLE'
    GameOverReason   = ''
    GameOverHandSig  = ''
    GameOverSawClear = $false
    EmptyBoardTicks  = 0

    # Round & Seat Tracking (Clockwise: Me[0] -> Left[2] -> Right[1] -> Me[0])
    LandlordSeat        = -1   # -1=Unknown, 0=Me, 1=Right, 2=Left
    LandlordLocked      = $false
    PendLandlordVal     = -1
    PendLandlordCnt     = 0
    HandLocked          = $false
    InitialHandMap      = @{}
    LiveMyHand          = @()
    LiveMyCount         = 0
    LiveLeftRanks       = @()
    LiveRightRanks      = @()
    LiveMyPlayRanks     = @()
    ActiveLeftCounts    = (New-Object int[] 15)
    ActiveRightCounts   = (New-Object int[] 15)
    PlaySeqCounter      = 0
    LeftPlaySeq         = 0
    RightPlaySeq        = 0
    MyPlaySeq           = 0
    RightCardCount      = 17
    LeftCardCount       = 17
    HudLeftLocked       = $false
    HudRightLocked      = $false
    HudMyLocked         = $false
    LastWorkerErrMsg    = ''
    RightPlayedTotal    = (New-Object int[] 15)
    LeftPlayedTotal     = (New-Object int[] 15)
    LastRightMove       = (New-Object int[] 15)
    LastLeftMove        = (New-Object int[] 15)
    ActionHistory       = (New-Object 'System.Collections.Generic.List[int[]]')
    BombsPlayed         = 0
    BottomRecorded      = $false

    # Turn-timer arrow tracking (exact turn indicator!)
    ActiveTurnSeat      = -1   # -1=None, 0=Me, 1=Right, 2=Left
    PendTurnVal         = -1
    PendTurnCnt         = 0
    TurnActedLeft       = $false
    TurnActedRight      = $false
    TurnActedMe         = $false
    HasNoPlayBanner     = $false
    NoPlayStreak        = 0

    # Clockwise 2-Bid Bidding Phase State (Me=0 -> Left=2 -> Right=1 -> Me=0)
    BidStartSeat        = -1   # -1=Unknown, 0=Me, 1=Right, 2=Left
    BidCounts           = @(0, 0, 0)              # [Me, Right, Left]
    BidPassed           = @($false, $false, $false)
    BidLeader           = -1
    BidTurnVisitsMe     = 0
    BidSawOtherTurn     = $false
    LastBidBtnVisible   = $false
    LastLeftBidAct      = 0    # 0=None, 1=Bid, 2=Pass
    LastRightBidAct     = 0
    PendLeftBidVal      = 0
    PendLeftBidCnt      = 0
    PendRightBidVal     = 0
    PendRightBidCnt     = 0
    PendStartBidVal     = -1
    PendStartBidCnt     = 0

    # Diagnostic runtime log dedup & overlay-overlap notice
    LastDiagScanSig     = ''
    OverlayOverlapWarned = $false

    # Dual-Constraint Play Self-Repair & In-Game Pass Bubble State
    PrePlayHudLeftCount  = -1
    PrePlayHudRightCount = -1
    LeftPlayHudSynced    = $true
    RightPlayHudSynced   = $true
    CurrentTableMove     = $null
    CurrentTableLeader   = -1
    LastLeftPassBub      = $false
    LastRightPassBub     = $false
    PendLeftPassBubCnt   = 0
    PendRightPassBubCnt  = 0

    # 2-Frame Stability Buffers
    PendBottomSig       = ''
    PendBottomCnt       = 0
    PendHandSig         = ''
    PendHandCnt         = 0
    LastLeftSig         = ''
    PendLeftSig         = ''
    PendLeftCnt         = 0
    LastRightSig        = ''
    PendRightSig        = ''
    PendRightCnt        = 0
    LastMyPlaySig       = ''
    PendMyPlaySig       = ''
    PendMyPlayCnt       = 0
    PendHudLeftVal      = -1
    PendHudLeftCnt      = 0
    PendHudRightVal     = -1
    PendHudRightCnt     = 0
    PendHudMyVal        = -1
    PendHudMyCnt        = 0

    # Solver Caching
    LastSolvedKey       = ''
    LastAdvice          = $null
}

# ============================================================
# Lightweight Rotating Runtime Diagnostic Logger (logs\session-YYYYMMDD.log)
# ============================================================
$script:LogDir = Join-Path $script:DataDir 'logs'
$script:LogInitialized = $false

function Write-DiagLog {
    param(
        [string]$Level = 'INFO',
        [string]$Message = ''
    )
    if ($TestOnly -or [string]::IsNullOrWhiteSpace($Message)) { return }
    try {
        if (-not $script:LogInitialized) {
            if (-not (Test-Path $script:LogDir)) {
                [void](New-Item -ItemType Directory -Path $script:LogDir -Force)
            }
            # Auto-prune logs older than 5 days so disk never bloats
            $cutoff = (Get-Date).AddDays(-5)
            Get-ChildItem -Path $script:LogDir -Filter 'session-*.log' -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -lt $cutoff } |
                ForEach-Object { Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue }
            $script:LogInitialized = $true
        }
        $logFile = Join-Path $script:LogDir ("session-{0}.log" -f (Get-Date).ToString('yyyyMMdd'))
        if (Test-Path $logFile) {
            $fi = Get-Item $logFile -ErrorAction SilentlyContinue
            if ($null -ne $fi -and $fi.Length -gt 3145728) {
                $bak = Join-Path $script:LogDir ("session-{0}.prev.log" -f (Get-Date).ToString('yyyyMMdd'))
                Move-Item $logFile $bak -Force -ErrorAction SilentlyContinue
            }
        }
        $line = "[{0}] [{1}] {2}{3}" -f (Get-Date).ToString('HH:mm:ss.fff'), $Level, $Message, [Environment]::NewLine
        [System.IO.File]::AppendAllText($logFile, $line, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function ConvertTo-SanitizedDiagText {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $out = $Text
    try {
        $uProfile = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
        if (-not [string]::IsNullOrWhiteSpace($uProfile)) {
            $out = $out.Replace($uProfile, 'C:\Users\<USER>')
        }
        $out = [System.Text.RegularExpressions.Regex]::Replace($out, '(?i)([A-Z]:\\Users\\)[^\\/\r\n"''<>|]+', '$1<USER>')
        $uName = [Environment]::UserName
        if (-not [string]::IsNullOrWhiteSpace($uName) -and $uName.Length -ge 2) {
            $out = $out.Replace($uName, '<USER>')
        }
    } catch {}
    return $out
}

function Export-DiagnosticReport {
    param([string]$OutPath = '')
    $now = Get-Date
    if ([string]::IsNullOrWhiteSpace($OutPath)) {
        $desk = [Environment]::GetFolderPath([Environment+SpecialFolder]::DesktopDirectory)
        if ([string]::IsNullOrWhiteSpace($desk) -or (-not (Test-Path $desk))) { $desk = $script:DataDir }
        $OutPath = Join-Path $desk ("环带斗牌求解器-诊断报告-{0}.txt" -f $now.ToString('yyyyMMdd-HHmmss'))
    }

    $cr = $script:State.CaptureRect
    $aspect = if ($cr.Height -gt 0) { [Math]::Round($cr.Width / [double]$cr.Height, 4) } else { 0 }
    $aspectHint = if ($aspect -ge 1.74 -and $aspect -le 1.81) { '标准 16:9 (OK)' } elseif ($aspect -gt 0) { '非 16:9 比例 (可能影响识别精度，建议改为 16:9 窗口模式)' } else { '未知' }
    $dpiScale = try { Get-WindowDpiScale } catch { 1.0 }
    $scr = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('================================================================')
    [void]$sb.AppendLine('环带斗牌求解器 (Huandai Card Solver) · 脱敏诊断报告')
    [void]$sb.AppendLine('================================================================')
    [void]$sb.AppendLine('【如何反馈问题】')
    [void]$sb.AppendLine('1. 打开 GitHub Issues 页面：https://github.com/qianmohuimen/huandai-card-solver/issues/new')
    [void]$sb.AppendLine('2. 简要写明遇到的问题（例如：哪一步漏牌/误判/报错），然后将本 .txt 文件直接拖拽进输入框上传即可。')
    [void]$sb.AppendLine('3. 也可在 B 站私信或评论区反馈；本文件已自动脱敏（不含系统用户名、个人路径、游戏截图与 UID）。')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('【环境体检摘要】')
    [void]$sb.AppendLine("报告时间      : $($now.ToString('yyyy-MM-dd HH:mm:ss'))")
    [void]$sb.AppendLine("程序版本      : v6.4.3 (StandaloneExe=$($script:IsStandaloneExe))")
    [void]$sb.AppendLine("操作系统      : $([Environment]::OSVersion.VersionString) (64BitOS=$([Environment]::Is64BitOperatingSystem))")
    [void]$sb.AppendLine("主屏分辨率    : $($scr.Width)x$($scr.Height) | DPI 缩放: $([Math]::Round($dpiScale * 100))%")
    [void]$sb.AppendLine("目标窗口状态  : $($script:State.TargetLabel) | 最小化=$($script:State.GameMinimized)")
    [void]$sb.AppendLine("抓屏客户区    : $($cr.Width)x$($cr.Height) | 宽高比=$aspect [$aspectHint]")
    [void]$sb.AppendLine("悬浮窗设置    : AntiCapture=$($script:State.AntiCapture) | Opacity=$($script:State.OpacityVal) | Width=$($script:State.WindowWidth)")
    [void]$sb.AppendLine("DouZero 权重  : IsLoaded=$($script:DouZero.IsLoaded) | LoadError=$($script:DouZero.LoadError)")
    [void]$sb.AppendLine("当前牌局状态  : Phase=$($script:State.GamePhase) | HandLocked=$($script:State.HandLocked) | LL=$($script:State.LandlordSeat) | Hud=(L=$($script:State.LeftCardCount),R=$($script:State.RightCardCount),M=$($script:State.LiveMyCount))")
    if (-not [string]::IsNullOrWhiteSpace($script:State.LastWorkerErrMsg)) {
        [void]$sb.AppendLine("最近后台异常  : $($script:State.LastWorkerErrMsg)")
    }
    [void]$sb.AppendLine('')

    $todayLog = Join-Path $script:LogDir ("session-{0}.log" -f $now.ToString('yyyyMMdd'))
    [void]$sb.AppendLine('---------------- 今日运行日志 (session log) ----------------')
    if (Test-Path $todayLog) {
        $rawLog = [System.IO.File]::ReadAllText($todayLog, [System.Text.UTF8Encoding]::new($false))
        if ($rawLog.Length -gt 260000) {
            $rawLog = "... (仅保留末尾 260 KB) ..." + [Environment]::NewLine + $rawLog.Substring($rawLog.Length - 260000)
        }
        [void]$sb.AppendLine($rawLog)
    } else {
        [void]$sb.AppendLine('(今日暂无运行记录)')
    }

    $crashLog = Join-Path $script:LogDir 'crash.log'
    if (Test-Path $crashLog) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('---------------- 崩溃记录 (crash.log) ----------------')
        $rawCrash = [System.IO.File]::ReadAllText($crashLog, [System.Text.UTF8Encoding]::new($false))
        if ($rawCrash.Length -gt 40000) { $rawCrash = $rawCrash.Substring($rawCrash.Length - 40000) }
        [void]$sb.AppendLine($rawCrash)
    }

    $finalText = ConvertTo-SanitizedDiagText -Text $sb.ToString()
    $outDir = Split-Path $OutPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($outDir) -and (-not (Test-Path $outDir))) {
        [void](New-Item -ItemType Directory -Path $outDir -Force)
    }
    [System.IO.File]::WriteAllText($OutPath, $finalText, [System.Text.UTF8Encoding]::new($false))
    return $OutPath
}

function Add-PlayLog {
    param(
        [string]$Text,
        [string]$AccentHex = '#E2E8F0'
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    Write-DiagLog -Level 'LOG' -Message $Text
    $ts = (Get-Date).ToString('HH:mm:ss')
    # Dim previous latest entry to create lyric-style focus on the newest line
    if ($script:LogEntries.Count -gt 0) {
        $prev = $script:LogEntries[$script:LogEntries.Count - 1]
        $script:LogEntries[$script:LogEntries.Count - 1] = [PSCustomObject]@{
            Time    = $prev.Time
            Message = $prev.Message
            Color   = '#64748B'
            Weight  = 'Normal'
        }
    }
    $script:LogEntries.Add([PSCustomObject]@{
        Time    = $ts
        Message = $Text
        Color   = $AccentHex
        Weight  = 'SemiBold'
    })
    while ($script:LogEntries.Count -gt 120) {
        $script:LogEntries.RemoveAt(0)
    }
    if ($null -ne $script:UI -and $script:UI.ContainsKey('LogListBox')) {
        $lb = $script:UI['LogListBox']
        if ($script:LogEntries.Count -gt 0) {
            $lb.ScrollIntoView($script:LogEntries[$script:LogEntries.Count - 1])
        }
    }
}

function Reset-MatchState {
    param([string]$ReasonLog = '')
    $script:State.Remaining = New-FullDeck54
    $script:State.BottomCards.Clear()
    $script:State.BottomSigLocked = ''
    $script:State.GamePhase = 'IDLE'
    $script:State.GameOverReason = ''
    $script:State.GameOverHandSig = ''
    $script:State.GameOverSawClear = $false
    $script:State.EmptyBoardTicks = 0
    $script:State.LandlordSeat = -1
    $script:State.LandlordLocked = $false
    $script:State.PendLandlordVal = -1
    $script:State.PendLandlordCnt = 0
    $script:State.HandLocked = $false
    $script:State.InitialHandMap = @{}
    $script:State.LiveMyHand = @()
    $script:State.LiveMyCount = 0
    $script:State.LiveLeftRanks = @()
    $script:State.LiveRightRanks = @()
    $script:State.LiveMyPlayRanks = @()
    $script:State.ActiveLeftCounts = New-Object int[] 15
    $script:State.ActiveRightCounts = New-Object int[] 15
    $script:State.PlaySeqCounter = 0
    $script:State.LeftPlaySeq = 0
    $script:State.RightPlaySeq = 0
    $script:State.MyPlaySeq = 0
    $script:State.RightCardCount = 17
    $script:State.LeftCardCount = 17
    $script:State.HudLeftLocked = $false
    $script:State.HudRightLocked = $false
    $script:State.HudMyLocked = $false
    $script:State.LastWorkerErrMsg = ''
    $script:State.RightPlayedTotal = New-Object int[] 15
    $script:State.LeftPlayedTotal = New-Object int[] 15
    $script:State.LastRightMove = New-Object int[] 15
    $script:State.LastLeftMove = New-Object int[] 15
    $script:State.ActionHistory = New-Object 'System.Collections.Generic.List[int[]]'
    $script:State.BombsPlayed = 0
    $script:State.BottomRecorded = $false
    $script:State.ActiveTurnSeat = -1
    $script:State.PendTurnVal = -1
    $script:State.PendTurnCnt = 0
    $script:State.TurnActedLeft = $false
    $script:State.TurnActedRight = $false
    $script:State.TurnActedMe = $false
    $script:State.HasNoPlayBanner = $false
    $script:State.NoPlayStreak = 0
    $script:State.BidStartSeat = -1
    $script:State.BidCounts = @(0, 0, 0)
    $script:State.BidPassed = @($false, $false, $false)
    $script:State.BidLeader = -1
    $script:State.BidTurnVisitsMe = 0
    $script:State.BidSawOtherTurn = $false
    $script:State.LastBidBtnVisible = $false
    $script:State.LastDiagScanSig = ''
    $script:State.OverlayOverlapWarned = $false
    $script:State.LastLeftBidAct = 0
    $script:State.LastRightBidAct = 0
    $script:State.PendLeftBidVal = 0
    $script:State.PendLeftBidCnt = 0
    $script:State.PendRightBidVal = 0
    $script:State.PendRightBidCnt = 0
    $script:State.PendStartBidVal = -1
    $script:State.PendStartBidCnt = 0
    $script:State.PrePlayHudLeftCount = -1
    $script:State.PrePlayHudRightCount = -1
    $script:State.LeftPlayHudSynced = $true
    $script:State.RightPlayHudSynced = $true
    $script:State.CurrentTableMove = $null
    $script:State.CurrentTableLeader = -1
    $script:State.LastLeftPassBub = $false
    $script:State.LastRightPassBub = $false
    $script:State.PendLeftPassBubCnt = 0
    $script:State.PendRightPassBubCnt = 0
    $script:State.PendBottomSig = ''
    $script:State.PendBottomCnt = 0
    $script:State.PendHandSig = ''
    $script:State.PendHandCnt = 0
    $script:State.LastLeftSig = ''
    $script:State.PendLeftSig = ''
    $script:State.PendLeftCnt = 0
    $script:State.LastRightSig = ''
    $script:State.PendRightSig = ''
    $script:State.PendRightCnt = 0
    $script:State.LastMyPlaySig = ''
    $script:State.PendMyPlaySig = ''
    $script:State.PendMyPlayCnt = 0
    $script:State.PendHudLeftVal = -1
    $script:State.PendHudLeftCnt = 0
    $script:State.PendHudRightVal = -1
    $script:State.PendHudRightCnt = 0
    $script:State.PendHudMyVal = -1
    $script:State.PendHudMyCnt = 0
    $script:State.LastSolvedKey = ''
    $script:State.LastAdvice = $null
    $script:VisionWorker.RequestCacheReset()
    if ($TestOnly) { $script:Vision.ResetFrameCache() }
    $script:LogEntries.Clear()
    if (-not [string]::IsNullOrWhiteSpace($ReasonLog)) {
        Add-PlayLog -Text $ReasonLog -AccentHex '#38BDF8'
    }
}

function Enter-GameOverState {
    param([string]$Reason)
    if ($script:State.GamePhase -eq 'GAME_OVER') { return }
    $script:State.GamePhase = 'GAME_OVER'
    $script:State.GameOverReason = $Reason
    $script:State.GameOverHandSig = Get-RankSignature -CardRanks @($script:State.LiveMyHand)
    $script:State.GameOverSawClear = $false
    $script:State.ActiveTurnSeat = -1
    $script:State.HasNoPlayBanner = $false
    $script:State.LastSolvedKey = ''
    Add-PlayLog -Text "🏁 本局已结束（$Reason），自动待机等待下一局" -AccentHex '#FBBF24'
}

function Set-LandlordSeatInternal {
    param([int]$Seat, [bool]$Force = $false)
    if ($Seat -lt 0 -or $Seat -gt 2) { return }
    if (-not $Force -and $script:State.LandlordLocked -and $script:State.LandlordSeat -eq $Seat) { return }
    $prev = [int]$script:State.LandlordSeat
    $script:State.LandlordSeat = $Seat
    $script:State.LandlordLocked = $true
    if (-not $script:State.HudRightLocked) {
        $rPlayed = [DouDizhuAI]::TotalCount($script:State.RightPlayedTotal)
        $rInit = if ($Seat -eq 1) { 20 } else { 17 }
        $script:State.RightCardCount = [Math]::Max(1, $rInit - $rPlayed)
    }
    if (-not $script:State.HudLeftLocked) {
        $lPlayed = [DouDizhuAI]::TotalCount($script:State.LeftPlayedTotal)
        $lInit = if ($Seat -eq 2) { 20 } else { 17 }
        $script:State.LeftCardCount = [Math]::Max(1, $lInit - $lPlayed)
    }
    $script:State.LastSolvedKey = ''
    if ($prev -ne $Seat) {
        $sName = switch ($Seat) { 0 { '我' } 1 { '右家' } 2 { '左家' } default { '未知' } }
        Add-PlayLog -Text "👑 识别军阀身份：$sName" -AccentHex '#A7F3D0'
    }
}

function Save-AppConfig {
    if ($TestOnly) { return }
    try {
        $payload = @{
            OpacityVal  = $script:State.OpacityVal
            AntiCapture = [bool]$script:State.AntiCapture
            WindowWidth = [Math]::Round([double]$script:State.WindowWidth, 1)
        }
        $json = $payload | ConvertTo-Json -Depth 2
        $cfgDir = Split-Path $script:ConfigFile -Parent
        if (-not [string]::IsNullOrWhiteSpace($cfgDir) -and -not (Test-Path $cfgDir)) {
            [void](New-Item -ItemType Directory -Path $cfgDir -Force)
        }
        [System.IO.File]::WriteAllText($script:ConfigFile, $json, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Load-AppConfig {
    if ($TestOnly) { return }
    try {
        if (Test-Path $script:ConfigFile) {
            $raw = [System.IO.File]::ReadAllText($script:ConfigFile, [System.Text.UTF8Encoding]::new($false))
            $obj = $raw | ConvertFrom-Json
            if ($null -ne $obj.PSObject.Properties['OpacityVal'] -and [double]$obj.OpacityVal -ge 0.35 -and [double]$obj.OpacityVal -le 1.0) {
                $script:State.OpacityVal = [double]$obj.OpacityVal
            }
            if ($null -ne $obj.PSObject.Properties['AntiCapture']) {
                $script:State.AntiCapture = [bool]$obj.AntiCapture
            }
            if ($null -ne $obj.PSObject.Properties['WindowWidth'] -and [double]$obj.WindowWidth -ge 380.0 -and [double]$obj.WindowWidth -le 1400.0) {
                $script:State.WindowWidth = [double]$obj.WindowWidth
            }
        }
    } catch {}
}

function Update-GameWindowTarget {
    if ($TestOnly) { return }
    $isMin = $false
    $title = ''
    $rect = [NativeOverlayHelper]::FindGameClientRect([ref]$isMin, [ref]$title)
    if (-not $rect.IsEmpty) {
        $script:State.GameMinimized = $false
        if ($rect -ne $script:State.CaptureRect) {
            $script:State.CaptureRect = $rect
            $script:VisionWorker.RequestCacheReset()
        }
        $script:State.TargetLabel = "Endfield $($rect.Width)×$($rect.Height)"
    } elseif ($isMin) {
        $script:State.GameMinimized = $true
        $script:State.TargetLabel = 'Endfield 已最小化'
    } else {
        $script:State.GameMinimized = $false
        $pb = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $script:State.CaptureRect = New-Object System.Drawing.Rectangle($pb.X, $pb.Y, $pb.Width, $pb.Height)
        $script:State.TargetLabel = "全屏 $($pb.Width)×$($pb.Height)"
    }
}

# ============================================================
# Batch Deduction, Clockwise Target Resolution & Deduplication
# ============================================================
function Test-IsBombOrRocket {
    param([int[]]$Counts15)
    $tot = [DouDizhuAI]::TotalCount($Counts15)
    if ($tot -eq 2 -and $Counts15[13] -eq 1 -and $Counts15[14] -eq 1) { return $true }
    if ($tot -eq 4) {
        for ($r = 0; $r -le 12; $r++) { if ($Counts15[$r] -eq 4) { return $true } }
    }
    return $false
}

function Mark-PlayedBottomCardsIfLandlord {
    param([string[]]$CardRanks, [int]$ActorSeat)
    if ($ActorSeat -ne $script:State.LandlordSeat) { return }
    foreach ($rk in $CardRanks) {
        foreach ($item in $script:State.BottomCards) {
            if (-not $item.Played -and $item.Rank -eq $rk) {
                $item.Played = $true
                break
            }
        }
    }
}

function Test-CountsSubset {
    param([int[]]$Sub, [int[]]$Sup)
    for ($i = 0; $i -lt 15; $i++) {
        if ($Sub[$i] -gt $Sup[$i]) { return $false }
    }
    return $true
}

function Convert-Counts15ToRanks {
    param([int[]]$Counts)
    $list = New-Object System.Collections.Generic.List[string]
    for ($r = 14; $r -ge 0; $r--) {
        for ($k = 0; $k -lt $Counts[$r]; $k++) {
            $list.Add([DouDizhuAI]::RankNames[$r])
        }
    }
    return $list.ToArray()
}

function Get-CountsDiffRanks {
    param([int[]]$Bigger, [int[]]$Smaller)
    $list = New-Object System.Collections.Generic.List[string]
    for ($r = 14; $r -ge 0; $r--) {
        $d = $Bigger[$r] - $Smaller[$r]
        for ($k = 0; $k -lt $d; $k++) {
            $list.Add([DouDizhuAI]::RankNames[$r])
        }
    }
    return $list.ToArray()
}

function Format-MoveLogSummary {
    param([int[]]$Counts15)
    $m = [DouDizhuAI]::ParsePlayedCards($Counts15)
    $cardsTxt = (Convert-Counts15ToRanks -Counts $Counts15) -join ' '
    if ($m.IsValid) { return "$cardsTxt ($($m.PatternLabel()))" }
    return "$cardsTxt (待补全)"
}

# Clockwise Table Target Resolver: Me(0) -> Left(2) -> Right(1) -> Me(0)
function Resolve-ClockwiseTableTarget {
    param(
        [string[]]$LeftRanks,
        [string[]]$RightRanks,
        [string[]]$MyRanks = @(),
        [int]$LeftSeq = 0,
        [int]$RightSeq = 0,
        [int]$MySeq = 0
    )
    $hasL = ($null -ne $LeftRanks -and $LeftRanks.Count -gt 0)
    $hasR = ($null -ne $RightRanks -and $RightRanks.Count -gt 0)
    $hasM = ($null -ne $MyRanks -and $MyRanks.Count -gt 0)

    if ($hasM -and $MySeq -gt 0 -and $MySeq -ge $LeftSeq -and $MySeq -ge $RightSeq) {
        $mM = [DouDizhuAI]::ParsePlayedCards([DouDizhuAI]::RanksToCounts([string[]]$MyRanks))
        $oppBeatMe = $false
        if ($hasL) {
            $mLChk = [DouDizhuAI]::ParsePlayedCards([DouDizhuAI]::RanksToCounts([string[]]$LeftRanks))
            if ($mLChk.IsValid -and $mM.IsValid -and $mLChk.Beats($mM)) { $oppBeatMe = $true }
        }
        if ($hasR) {
            $mRChk = [DouDizhuAI]::ParsePlayedCards([DouDizhuAI]::RanksToCounts([string[]]$RightRanks))
            if ($mRChk.IsValid -and $mM.IsValid -and $mRChk.Beats($mM)) { $oppBeatMe = $true }
        }
        if (-not $oppBeatMe) {
            return [PSCustomObject]@{ LeaderSeat = 0; TableCounts = $null; WaitingOpponents = $true }
        }
    }

    if ($hasR -and (-not $hasL)) {
        return [PSCustomObject]@{ LeaderSeat = 1; TableCounts = [DouDizhuAI]::RanksToCounts([string[]]$RightRanks); WaitingOpponents = $false }
    }
    if ($hasL -and (-not $hasR)) {
        return [PSCustomObject]@{ LeaderSeat = 2; TableCounts = [DouDizhuAI]::RanksToCounts([string[]]$LeftRanks); WaitingOpponents = $false }
    }
    if ($hasL -and $hasR) {
        $lCounts = [DouDizhuAI]::RanksToCounts([string[]]$LeftRanks)
        $rCounts = [DouDizhuAI]::RanksToCounts([string[]]$RightRanks)
        $mL = [DouDizhuAI]::ParsePlayedCards($lCounts)
        $mR = [DouDizhuAI]::ParsePlayedCards($rCounts)

        if ($mR.IsValid -and ((-not $mL.IsValid) -or $mR.Beats($mL))) {
            return [PSCustomObject]@{ LeaderSeat = 1; TableCounts = $rCounts; WaitingOpponents = $false }
        }
        if ($mL.IsValid -and $mL.Beats($mR) -and $LeftSeq -gt $RightSeq) {
            return [PSCustomObject]@{ LeaderSeat = 2; TableCounts = $lCounts; WaitingOpponents = $false }
        }
        return [PSCustomObject]@{ LeaderSeat = 1; TableCounts = $rCounts; WaitingOpponents = $false }
    }
    return [PSCustomObject]@{ LeaderSeat = 0; TableCounts = $null; WaitingOpponents = $false }
}

function Apply-BatchDeduction {
    param(
        [string[]]$CardRanks,
        [int]$ActorSeat = -1,
        [bool]$SuppressHistoryAppend = $false
    )
    if ($null -eq $CardRanks -or $CardRanks.Count -eq 0) { return }

    foreach ($rk in $CardRanks) {
        if ($script:State.Remaining.ContainsKey($rk) -and [int]$script:State.Remaining[$rk] -gt 0) {
            $script:State.Remaining[$rk] = [int]$script:State.Remaining[$rk] - 1
        }
    }

    $cnt15 = [DouDizhuAI]::RanksToCounts([string[]]$CardRanks)
    if ($ActorSeat -eq 1 -or $ActorSeat -eq 2) {
        if (Test-IsBombOrRocket -Counts15 $cnt15) { $script:State.BombsPlayed++ }
        if (-not $SuppressHistoryAppend) {
            # Quarantine invalid/partial observations: never pollute DouZero ActionHistory with illegal moves!
            if (([DouDizhuAI]::ParsePlayedCards($cnt15)).IsValid) {
                $script:State.ActionHistory.Add($cnt15)
            }
        }
        Mark-PlayedBottomCardsIfLandlord -CardRanks $CardRanks -ActorSeat $ActorSeat

        if ($ActorSeat -eq 1) {
            for ($i = 0; $i -lt 15; $i++) { $script:State.RightPlayedTotal[$i] += $cnt15[$i] }
            $script:State.LastRightMove = $cnt15
            if (-not $script:State.HudRightLocked) {
                $script:State.RightCardCount = [Math]::Max(0, $script:State.RightCardCount - $CardRanks.Count)
            }
        } else {
            for ($i = 0; $i -lt 15; $i++) { $script:State.LeftPlayedTotal[$i] += $cnt15[$i] }
            $script:State.LastLeftMove = $cnt15
            if (-not $script:State.HudLeftLocked) {
                $script:State.LeftCardCount = [Math]::Max(0, $script:State.LeftCardCount - $CardRanks.Count)
            }
        }
    }
}

# Dual-Constraint Opponent Play Self-Repair:
# Combines (1) Dou Dizhu beat legality vs CurrentTableMove and (2) HUD remaining card-count delta
# to auto-repair 1-card occlusion/glare misses (e.g. Pair K K seen as K over Pair J J!).
function Repair-ObservedOpponentPlay {
    param(
        [int]$ActorSeat,
        [string[]]$RawRanks,
        [int]$HudDelta = 0,
        [int[]]$AlreadyActiveCounts = $null
    )
    if ($null -eq $RawRanks -or $RawRanks.Count -eq 0) {
        return [PSCustomObject]@{ Ranks = @(); Repaired = $false; Reason = '' }
    }

    $cnt15 = [DouDizhuAI]::RanksToCounts([string[]]$RawRanks)
    $obsTot = [DouDizhuAI]::TotalCount($cnt15)
    $obsMove = [DouDizhuAI]::ParsePlayedCards($cnt15)

    $prevMove = $null
    if ($script:State.CurrentTableLeader -ge 0 -and $script:State.CurrentTableLeader -ne $ActorSeat -and
        $null -ne $script:State.CurrentTableMove -and $script:State.CurrentTableMove.IsValid) {
        $prevMove = $script:State.CurrentTableMove
    }

    # If observation already satisfies both rule legality and HUD delta (if known), return as-is
    $ruleOk = ($obsMove.IsValid -and ($null -eq $prevMove -or $obsMove.Beats($prevMove)))
    $hudOk = ($HudDelta -le 0 -or $HudDelta -eq $obsTot)
    if ($ruleOk -and $hudOk) {
        return [PSCustomObject]@{ Ranks = $RawRanks; Repaired = $false; Reason = '' }
    }

    # Available outer cards (including any cards already deducted in AlreadyActiveCounts for this zone)
    $avail15 = Convert-RemainingMapToCounts15 -RemMap $script:State.Remaining
    if ($null -ne $AlreadyActiveCounts) {
        for ($i = 0; $i -lt 15; $i++) { $avail15[$i] += $AlreadyActiveCounts[$i] }
    }

    # Case 1: Pair missed as Single (e.g. K K seen as K while beating Pair J J, OR HudDelta == 2)
    if ($obsTot -eq 1) {
        $r = -1
        for ($i = 0; $i -le 12; $i++) { if ($cnt15[$i] -eq 1) { $r = $i; break } }
        if ($r -ge 0 -and $avail15[$r] -ge 2) {
            $pairBeatsPrev = ($null -ne $prevMove -and $prevMove.Type -eq [MoveType]::Pair -and $r -gt $prevMove.MainRank)
            $ruleTrigger = ($pairBeatsPrev -and ($HudDelta -le 0 -or $HudDelta -eq 2))
            $hudTrigger  = ($HudDelta -eq 2 -and ($null -eq $prevMove -or $pairBeatsPrev))
            if ($ruleTrigger -or $hudTrigger) {
                $rkName = [DouDizhuAI]::RankNames[$r]
                return [PSCustomObject]@{ Ranks = @($rkName, $rkName); Repaired = $true; Reason = '校验补全' }
            }
        }
    }

    # Case 2: Triple missed as Pair (obsTot == 2, same rank r <= 12)
    if ($obsTot -eq 2 -and $obsMove.IsValid -and $obsMove.Type -eq [MoveType]::Pair -and $obsMove.MainRank -le 12) {
        $r = $obsMove.MainRank
        if ($avail15[$r] -ge 3) {
            $triBeatsPrev = ($null -ne $prevMove -and $prevMove.Type -eq [MoveType]::Triple -and $r -gt $prevMove.MainRank)
            $ruleTrigger = ($triBeatsPrev -and ($HudDelta -le 0 -or $HudDelta -eq 3))
            $hudTrigger  = ($HudDelta -eq 3 -and ($null -eq $prevMove -or $triBeatsPrev))
            if ($ruleTrigger -or $hudTrigger) {
                $rkName = [DouDizhuAI]::RankNames[$r]
                return [PSCustomObject]@{ Ranks = @($rkName, $rkName, $rkName); Repaired = $true; Reason = '校验补全' }
            }
        }
    }

    # Case 3: Bomb missed as Single/Pair/Triple (e.g. A A A A occluded to A / A A / A A A)
    # When HudDelta == 4 (or >= 4 against Single/Pair/Triple where raw cannot legally beat prevMove)
    # and all observed cards share one rank r <= 12 with >= 4 available -> mathematically MUST be Bomb r r r r!
    if ($obsTot -ge 1 -and $obsTot -le 3 -and $HudDelta -ge 4 -and $obsMove.IsValid -and $obsMove.MainRank -le 12 -and
        ($obsMove.Type -eq [MoveType]::Single -or $obsMove.Type -eq [MoveType]::Pair -or $obsMove.Type -eq [MoveType]::Triple)) {
        $r = $obsMove.MainRank
        $exactFour = ($HudDelta -eq 4)
        $beatsNothing = ($null -ne $prevMove -and (-not $obsMove.Beats($prevMove)) -and
                         ($prevMove.Type -eq [MoveType]::Single -or $prevMove.Type -eq [MoveType]::Pair -or $prevMove.Type -eq [MoveType]::Triple))
        $allowBomb = ($exactFour -and ($obsTot -eq 3 -or ($null -ne $prevMove -and $prevMove.Type -ne [MoveType]::TripleSingle))) -or
                     ($beatsNothing -and $HudDelta -ge 4)
        if ($allowBomb -and $avail15[$r] -ge 4 -and ($null -eq $prevMove -or $prevMove.Type -ne [MoveType]::TripleSingle)) {
            $bombCnt = New-Object int[] 15; $bombCnt[$r] = 4
            $bombM = [DouDizhuAI]::ParsePlayedCards($bombCnt)
            if ($null -eq $prevMove -or $bombM.Beats($prevMove)) {
                $rkName = [DouDizhuAI]::RankNames[$r]
                return [PSCustomObject]@{ Ranks = @($rkName, $rkName, $rkName, $rkName); Repaired = $true; Reason = '炸弹校验补全' }
            }
        }
    }

    # Case 4a: Straight with EXACTLY ONE internal missing rank (e.g. K Q J _ 9 8 7 -> K Q J 10 9 8 7, K Q J _ 9 8 -> K Q J 10 9 8)!
    if ($obsTot -ge 4) {
        $allSingleIn = $true; $minR = 99; $maxR = -1
        for ($i = 0; $i -lt 15; $i++) {
            if ($cnt15[$i] -gt 1 -or ($cnt15[$i] -eq 1 -and $i -gt 11)) { $allSingleIn = $false; break }
            if ($cnt15[$i] -eq 1) {
                if ($i -lt $minR) { $minR = $i }
                if ($i -gt $maxR) { $maxR = $i }
            }
        }
        if ($allSingleIn -and ($maxR - $minR + 1) -eq ($obsTot + 1)) {
            $missR = -1
            for ($i = $minR; $i -le $maxR; $i++) { if ($cnt15[$i] -eq 0) { $missR = $i; break } }
            $canUseMiss = ($ActorSeat -eq 0) -or ($missR -ge 0 -and $avail15[$missR] -ge 1)
            if ($missR -ge 0 -and $canUseMiss -and ($HudDelta -le 0 -or $HudDelta -eq ($obsTot + 1))) {
                $cand = [int[]]$cnt15.Clone(); $cand[$missR] = 1
                $cm = [DouDizhuAI]::ParsePlayedCards($cand)
                if ($cm.IsValid -and $cm.Type -eq [MoveType]::Straight -and ($null -eq $prevMove -or $cm.Beats($prevMove))) {
                    $fixedRanks = @(Convert-Counts15ToRanks -Counts $cand)
                    return [PSCustomObject]@{ Ranks = $fixedRanks; Repaired = $true; Reason = '顺子缺张补全' }
                }
            }
        }
    }

    # Case 4b: Pair-Straight (连对) with EXACTLY ONE internal missing pair (e.g. J J _ _ 9 9 -> J J 10 10 9 9)
    # OR missing 1 single card (e.g. J J 10 9 9 -> J J 10 10 9 9)!
    if ($obsTot -ge 4) {
        $validPairRange = $true; $minP = 99; $maxP = -1; $cnt2 = 0; $cnt1 = 0; $singleAt = -1
        for ($i = 0; $i -lt 15; $i++) {
            if ($cnt15[$i] -gt 2 -or ($cnt15[$i] -gt 0 -and $i -gt 11)) { $validPairRange = $false; break }
            if ($cnt15[$i] -gt 0) {
                if ($i -lt $minP) { $minP = $i }
                if ($i -gt $maxP) { $maxP = $i }
                if ($cnt15[$i] -eq 2) { $cnt2++ } else { $cnt1++; $singleAt = $i }
            }
        }
        $spanP = $maxP - $minP + 1
        if ($validPairRange -and $spanP -ge 3) {
            # Subcase i: Missing 1 full internal pair (e.g. J J 9 9 -> J J 10 10 9 9)
            if ($cnt1 -eq 0 -and $cnt2 -eq ($spanP - 1) -and ($HudDelta -le 0 -or $HudDelta -eq ($spanP * 2))) {
                $missP = -1
                for ($i = $minP; $i -le $maxP; $i++) { if ($cnt15[$i] -eq 0) { $missP = $i; break } }
                $canUseP = ($ActorSeat -eq 0) -or ($missP -ge 0 -and $avail15[$missP] -ge 2)
                if ($missP -ge 0 -and $canUseP) {
                    $cand = [int[]]$cnt15.Clone(); $cand[$missP] = 2
                    $cm = [DouDizhuAI]::ParsePlayedCards($cand)
                    if ($cm.IsValid -and $cm.Type -eq [MoveType]::PairStraight -and ($null -eq $prevMove -or $cm.Beats($prevMove))) {
                        $fixedRanks = @(Convert-Counts15ToRanks -Counts $cand)
                        return [PSCustomObject]@{ Ranks = $fixedRanks; Repaired = $true; Reason = '连对缺张补全' }
                    }
                }
            }
            # Subcase ii: Missing 1 card inside contiguous pair-straight (e.g. J J 10 9 9 -> J J 10 10 9 9)
            if ($cnt1 -eq 1 -and $cnt2 -eq ($spanP - 1) -and ($HudDelta -le 0 -or $HudDelta -eq ($spanP * 2))) {
                $canUse1 = ($ActorSeat -eq 0) -or ($singleAt -ge 0 -and $avail15[$singleAt] -ge 2)
                if ($singleAt -ge 0 -and $canUse1) {
                    $cand = [int[]]$cnt15.Clone(); $cand[$singleAt] = 2
                    $cm = [DouDizhuAI]::ParsePlayedCards($cand)
                    if ($cm.IsValid -and $cm.Type -eq [MoveType]::PairStraight -and ($null -eq $prevMove -or $cm.Beats($prevMove))) {
                        $fixedRanks = @(Convert-Counts15ToRanks -Counts $cand)
                        return [PSCustomObject]@{ Ranks = $fixedRanks; Repaired = $true; Reason = '连对缺张补全' }
                    }
                }
            }
        }
    }

    # Case 4c: Straight (length L >= 5) missing 1 end card -> repair ONLY when unique legal completion exists!
    $targetLen = 0
    if ($null -ne $prevMove -and $prevMove.Type -eq [MoveType]::Straight -and $obsTot -eq ($prevMove.TotalCards - 1) -and ($HudDelta -le 0 -or $HudDelta -eq $prevMove.TotalCards)) {
        $targetLen = $prevMove.TotalCards
    } elseif ($null -eq $prevMove -and $HudDelta -ge 5 -and $obsTot -eq ($HudDelta - 1)) {
        $targetLen = $HudDelta
    }
    if ($targetLen -ge 5) {
        $allSingle = $true; $minR = 99; $maxR = -1
        for ($i = 0; $i -lt 15; $i++) {
            if ($cnt15[$i] -gt 1 -or ($cnt15[$i] -eq 1 -and $i -gt 11)) { $allSingle = $false; break }
            if ($cnt15[$i] -eq 1) {
                if ($i -lt $minR) { $minR = $i }
                if ($i -gt $maxR) { $maxR = $i }
            }
        }
        if ($allSingle -and ($maxR - $minR + 1) -eq $obsTot) {
            $validCands = New-Object System.Collections.ArrayList
            foreach ($addR in @(($maxR + 1), ($minR - 1))) {
                if ($addR -ge 0 -and $addR -le 11 -and $avail15[$addR] -ge 1) {
                    $cand = [int[]]$cnt15.Clone(); $cand[$addR] = 1
                    $cm = [DouDizhuAI]::ParsePlayedCards($cand)
                    if ($cm.IsValid -and $cm.Type -eq [MoveType]::Straight -and ($null -eq $prevMove -or $cm.Beats($prevMove))) {
                        [void]$validCands.Add($cand)
                    }
                }
            }
            if ($validCands.Count -eq 1) {
                $fixedRanks = @(Convert-Counts15ToRanks -Counts ([int[]]$validCands[0]))
                return [PSCustomObject]@{ Ranks = $fixedRanks; Repaired = $true; Reason = '校验补全' }
            }
        }
    }

    return [PSCustomObject]@{ Ranks = $RawRanks; Repaired = $false; Reason = '' }
}

# Post-HUD upgrade: if an opponent's free-lead play landed 1 frame BEFORE HUD dropped (e.g. K landed,
# then next frame HUD dropped by 2), upgrade the active zone cleanly without double-deducting!
function Try-PostHudUpgradeOpponentPlay {
    param([int]$ActorSeat)
    $isRight = ($ActorSeat -eq 1)
    if ($isRight) {
        if ($script:State.RightPlayHudSynced -or (-not $script:State.HudRightLocked) -or $script:State.PrePlayHudRightCount -lt 0) { return $false }
        $hudDelta = $script:State.PrePlayHudRightCount - $script:State.RightCardCount
        if ($hudDelta -le 0) { return $false }
        $active = $script:State.ActiveRightCounts
        $curRanks = @($script:State.LiveRightRanks)
    } else {
        if ($script:State.LeftPlayHudSynced -or (-not $script:State.HudLeftLocked) -or $script:State.PrePlayHudLeftCount -lt 0) { return $false }
        $hudDelta = $script:State.PrePlayHudLeftCount - $script:State.LeftCardCount
        if ($hudDelta -le 0) { return $false }
        $active = $script:State.ActiveLeftCounts
        $curRanks = @($script:State.LiveLeftRanks)
    }

    $activeTot = [DouDizhuAI]::TotalCount($active)
    if ($activeTot -eq 0) {
        if ($isRight) { $script:State.PrePlayHudRightCount = $script:State.RightCardCount; $script:State.RightPlayHudSynced = $true }
        else          { $script:State.PrePlayHudLeftCount  = $script:State.LeftCardCount;  $script:State.LeftPlayHudSynced  = $true }
        return $false
    }
    if ($activeTot -eq $hudDelta) {
        if ($isRight) { $script:State.PrePlayHudRightCount = $script:State.RightCardCount; $script:State.RightPlayHudSynced = $true }
        else          { $script:State.PrePlayHudLeftCount  = $script:State.LeftCardCount;  $script:State.LeftPlayHudSynced  = $true }
        return $false
    }

    $rep = Repair-ObservedOpponentPlay -ActorSeat $ActorSeat -RawRanks $curRanks -HudDelta $hudDelta -AlreadyActiveCounts $active
    if ($rep.Repaired) {
        $newCounts = [DouDizhuAI]::RanksToCounts([string[]]$rep.Ranks)
        if (Test-CountsSubset -Sub $active -Sup $newCounts) {
            $deltaRanks = @(Get-CountsDiffRanks -Bigger $newCounts -Smaller $active)
            if ($deltaRanks.Count -gt 0) {
                Apply-BatchDeduction -CardRanks $deltaRanks -ActorSeat $ActorSeat -SuppressHistoryAppend $true
            }
            $icon = if ($isRight) { '▶ 右家' } else { '◀ 左家' }
            $col  = if ($isRight) { '#93C5FD' } else { '#FDE047' }
            if ($isRight) {
                $script:State.ActiveRightCounts = $newCounts
                $script:State.LiveRightRanks = @(Convert-Counts15ToRanks -Counts $newCounts)
                $script:State.LastRightMove = $newCounts
                $script:State.PrePlayHudRightCount = $script:State.RightCardCount
                $script:State.RightPlayHudSynced = $true
            } else {
                $script:State.ActiveLeftCounts = $newCounts
                $script:State.LiveLeftRanks = @(Convert-Counts15ToRanks -Counts $newCounts)
                $script:State.LastLeftMove = $newCounts
                $script:State.PrePlayHudLeftCount = $script:State.LeftCardCount
                $script:State.LeftPlayHudSynced = $true
            }
            $pm = [DouDizhuAI]::ParsePlayedCards($newCounts)
            if ($pm.IsValid) { $script:State.CurrentTableMove = $pm; $script:State.CurrentTableLeader = $ActorSeat }
            if ($script:State.ActionHistory.Count -gt 0) {
                $script:State.ActionHistory[$script:State.ActionHistory.Count - 1] = $newCounts
            }
            $remN = if ($isRight) { $script:State.RightCardCount } else { $script:State.LeftCardCount }
            Add-PlayLog -Text "$icon 补全出牌：$(Format-MoveLogSummary -Counts15 $newCounts)·余牌校验 [剩$remN]" -AccentHex $col
            return $true
        }
    }

    if ($isRight) { $script:State.PrePlayHudRightCount = $script:State.RightCardCount; $script:State.RightPlayHudSynced = $true }
    else          { $script:State.PrePlayHudLeftCount  = $script:State.LeftCardCount;  $script:State.LeftPlayHudSynced  = $true }
    return $false
}

# Deduplication-safe opponent play zone updater with dual-constraint repair & lyric play-log emission
function Update-OpponentPlayZone {
    param(
        [int]$ActorSeat,        # 1=Right, 2=Left
        [string[]]$NewRanks
    )
    $isRight = ($ActorSeat -eq 1)
    $active = if ($isRight) { $script:State.ActiveRightCounts } else { $script:State.ActiveLeftCounts }
    $icon = if ($isRight) { '▶ 右家' } else { '◀ 左家' }
    $col = if ($isRight) { '#93C5FD' } else { '#FDE047' }

    if ($null -eq $NewRanks -or $NewRanks.Count -eq 0) {
        $wasActive = ([DouDizhuAI]::TotalCount($active) -gt 0)
        if ($isRight) {
            $script:State.ActiveRightCounts = New-Object int[] 15
            $script:State.LiveRightRanks = @()
            if ($script:State.HudRightLocked) { $script:State.PrePlayHudRightCount = $script:State.RightCardCount }
            $script:State.RightPlayHudSynced = $true
        } else {
            $script:State.ActiveLeftCounts = New-Object int[] 15
            $script:State.LiveLeftRanks = @()
            if ($script:State.HudLeftLocked) { $script:State.PrePlayHudLeftCount = $script:State.LeftCardCount }
            $script:State.LeftPlayHudSynced = $true
        }
        return $wasActive
    }

    $rawCounts = [DouDizhuAI]::RanksToCounts([string[]]$NewRanks)
    $activeTot = [DouDizhuAI]::TotalCount($active)

    if ($activeTot -gt 0) {
        # Strict/equal subset (flicker missing 1 card) -> IGNORE! Never overwrite full hand!
        if (Test-CountsSubset -Sub $rawCounts -Sup $active) {
            return $false
        }
        # Superset (animation completing full hand) -> Repair if needed, deduct ONLY delta & quarantine invalid from ActionHistory!
        if (Test-CountsSubset -Sub $active -Sup $rawCounts) {
            $hudDeltaSup = 0
            if ($isRight) {
                if ($script:State.HudRightLocked -and $script:State.PrePlayHudRightCount -ge 0) {
                    $d = $script:State.PrePlayHudRightCount - $script:State.RightCardCount
                    if ($d -gt 0 -and $d -le 20) { $hudDeltaSup = $d }
                }
            } else {
                if ($script:State.HudLeftLocked -and $script:State.PrePlayHudLeftCount -ge 0) {
                    $d = $script:State.PrePlayHudLeftCount - $script:State.LeftCardCount
                    if ($d -gt 0 -and $d -le 20) { $hudDeltaSup = $d }
                }
            }
            $repSup = Repair-ObservedOpponentPlay -ActorSeat $ActorSeat -RawRanks $NewRanks -HudDelta $hudDeltaSup -AlreadyActiveCounts $active
            $supCounts = [DouDizhuAI]::RanksToCounts([string[]]$repSup.Ranks)
            $wasPrevValid = ([DouDizhuAI]::ParsePlayedCards($active)).IsValid

            $deltaRanks = @(Get-CountsDiffRanks -Bigger $supCounts -Smaller $active)
            if ($deltaRanks.Count -gt 0) {
                Apply-BatchDeduction -CardRanks $deltaRanks -ActorSeat $ActorSeat -SuppressHistoryAppend $true
            }
            if ($isRight) {
                $script:State.ActiveRightCounts = $supCounts
                $script:State.LiveRightRanks = @(Convert-Counts15ToRanks -Counts $supCounts)
                $script:State.LastRightMove = $supCounts
                $script:State.TurnActedRight = $true
                $script:State.PlaySeqCounter++; $script:State.RightPlaySeq = $script:State.PlaySeqCounter
                if ($script:State.HudRightLocked -and $script:State.PrePlayHudRightCount -gt $script:State.RightCardCount) {
                    $script:State.PrePlayHudRightCount = $script:State.RightCardCount
                    $script:State.RightPlayHudSynced = $true
                }
            } else {
                $script:State.ActiveLeftCounts = $supCounts
                $script:State.LiveLeftRanks = @(Convert-Counts15ToRanks -Counts $supCounts)
                $script:State.LastLeftMove = $supCounts
                $script:State.TurnActedLeft = $true
                $script:State.PlaySeqCounter++; $script:State.LeftPlaySeq = $script:State.PlaySeqCounter
                if ($script:State.HudLeftLocked -and $script:State.PrePlayHudLeftCount -gt $script:State.LeftCardCount) {
                    $script:State.PrePlayHudLeftCount = $script:State.LeftCardCount
                    $script:State.LeftPlayHudSynced = $true
                }
            }
            $pmSup = [DouDizhuAI]::ParsePlayedCards($supCounts)
            if ($pmSup.IsValid) {
                $script:State.CurrentTableMove = $pmSup
                $script:State.CurrentTableLeader = $ActorSeat
                if ($wasPrevValid -and $script:State.ActionHistory.Count -gt 0) {
                    $script:State.ActionHistory[$script:State.ActionHistory.Count - 1] = $supCounts
                } else {
                    $script:State.ActionHistory.Add($supCounts)
                }
            }
            $remN = if ($isRight) { $script:State.RightCardCount } else { $script:State.LeftCardCount }
            $repTagS = if ($repSup.Repaired) { "·$($repSup.Reason)" } else { '' }
            Add-PlayLog -Text "$icon 补全出牌：$(Format-MoveLogSummary -Counts15 $supCounts)$repTagS [剩$remN]" -AccentHex $col
            return $true
        }
    }

    # Fresh play -> apply Dual-Constraint Self-Repair (Rule legality + HUD count delta)
    $hudDelta = 0
    if ($isRight) {
        if ($script:State.HudRightLocked -and $script:State.PrePlayHudRightCount -ge 0) {
            $d = $script:State.PrePlayHudRightCount - $script:State.RightCardCount
            if ($d -gt 0 -and $d -le 20) { $hudDelta = $d }
        }
    } else {
        if ($script:State.HudLeftLocked -and $script:State.PrePlayHudLeftCount -ge 0) {
            $d = $script:State.PrePlayHudLeftCount - $script:State.LeftCardCount
            if ($d -gt 0 -and $d -le 20) { $hudDelta = $d }
        }
    }

    $rep = Repair-ObservedOpponentPlay -ActorSeat $ActorSeat -RawRanks $NewRanks -HudDelta $hudDelta
    $finalRanks = [string[]]$rep.Ranks
    $newCounts = [DouDizhuAI]::RanksToCounts($finalRanks)
    $finalTot = [DouDizhuAI]::TotalCount($newCounts)
    $pmNew = [DouDizhuAI]::ParsePlayedCards($newCounts)
    $prevTable = if ($script:State.CurrentTableLeader -ge 0 -and $script:State.CurrentTableLeader -ne $ActorSeat -and
                     $null -ne $script:State.CurrentTableMove -and $script:State.CurrentTableMove.IsValid) { $script:State.CurrentTableMove } else { $null }
    $beatsTable = ($pmNew.IsValid -and ($null -eq $prevTable -or $pmNew.Beats($prevTable)))

    Apply-BatchDeduction -CardRanks $finalRanks -ActorSeat $ActorSeat -SuppressHistoryAppend (-not $beatsTable)
    if ($isRight) {
        $script:State.ActiveRightCounts = $newCounts
        $script:State.LiveRightRanks = @(Convert-Counts15ToRanks -Counts $newCounts)
        $script:State.TurnActedRight = $true
        $script:State.PlaySeqCounter++; $script:State.RightPlaySeq = $script:State.PlaySeqCounter
        if ($hudDelta -gt 0) {
            $script:State.PrePlayHudRightCount = $script:State.RightCardCount
            $script:State.RightPlayHudSynced = $true
        } else {
            $script:State.RightPlayHudSynced = $false
        }
        # Cross-turn sync: if Left's active play zone is empty, freeze Left's PrePlayHud baseline at its current HUD count
        if ($script:State.HudLeftLocked -and [DouDizhuAI]::TotalCount($script:State.ActiveLeftCounts) -eq 0) {
            $script:State.PrePlayHudLeftCount = $script:State.LeftCardCount
        }
    } else {
        $script:State.ActiveLeftCounts = $newCounts
        $script:State.LiveLeftRanks = @(Convert-Counts15ToRanks -Counts $newCounts)
        $script:State.TurnActedLeft = $true
        $script:State.PlaySeqCounter++; $script:State.LeftPlaySeq = $script:State.PlaySeqCounter
        if ($hudDelta -gt 0) {
            $script:State.PrePlayHudLeftCount = $script:State.LeftCardCount
            $script:State.LeftPlayHudSynced = $true
        } else {
            $script:State.LeftPlayHudSynced = $false
        }
        if ($script:State.HudRightLocked -and [DouDizhuAI]::TotalCount($script:State.ActiveRightCounts) -eq 0) {
            $script:State.PrePlayHudRightCount = $script:State.RightCardCount
        }
    }
    if ($beatsTable) { $script:State.CurrentTableMove = $pmNew; $script:State.CurrentTableLeader = $ActorSeat }

    $remN = if ($isRight) { $script:State.RightCardCount } else { $script:State.LeftCardCount }
    $repTag = if ($rep.Repaired) { "·$($rep.Reason)" } elseif (-not $beatsTable) { '·疑似被遮挡' } else { '' }
    Add-PlayLog -Text "$icon 出牌：$(Format-MoveLogSummary -Counts15 $newCounts)$repTag [剩$remN]" -AccentHex $col
    return $true
}

function Set-BottomCardsAuto {
    param([string[]]$CardRanks)
    $script:State.BottomCards.Clear()
    foreach ($rk in $CardRanks) {
        [void]$script:State.BottomCards.Add([PSCustomObject]@{ Rank = $rk; Played = $false })
    }
    $script:State.BottomRecorded = $true
    $script:State.BottomSigLocked = Get-RankSignature -CardRanks $CardRanks
    Add-PlayLog -Text "🂠 翻开底牌：$($CardRanks -join ' ')" -AccentHex '#FBBF24'
}

function Refresh-AISolver {
    param([bool]$IsBiddingScreen = $false, [bool]$Force = $false)

    if ($script:State.GamePhase -eq 'GAME_OVER') { return $false }

    $myRanks = @($script:State.LiveMyHand)
    if ($myRanks.Count -eq 0) { return $false }
    $hCounts = [DouDizhuAI]::RanksToCounts([string[]]$myRanks)

    # Case 1: Bidding Phase (17 cards dealt, Landlord NOT decided yet -> Bayesian conditional evaluation!)
    if ((-not $script:State.BottomRecorded) -and (-not $script:State.LandlordLocked) -and (-not $script:State.HandLocked) -and $myRanks.Count -eq 17) {
        $script:State.GamePhase = 'BIDDING'
        $bc = [int[]]@([int]$script:State.BidCounts[0], [int]$script:State.BidCounts[1], [int]$script:State.BidCounts[2])
        $bp = [bool[]]@([bool]$script:State.BidPassed[0], [bool]$script:State.BidPassed[1], [bool]$script:State.BidPassed[2])
        $bs = [int]$script:State.BidStartSeat
        $bl = [int]$script:State.BidLeader
        $bidKey = "BID|$bs|$bl|$($bc -join ',')|$($bp -join ',')|" + (Get-RankSignature -CardRanks $myRanks)
        if (-not $Force -and $bidKey -eq $script:State.LastSolvedKey) { return $false }
        $script:State.LastSolvedKey = $bidKey
        if ($script:DouZero.IsLoaded) {
            $script:State.LastAdvice = $script:DouZero.EvaluateBiddingConditional($hCounts, $bs, $bc, $bp, $bl, 22)
        } else {
            $script:State.LastAdvice = [DouDizhuAI]::EvaluateBiddingConditional($hCounts, $bs, $bc, $bp, $bl, 80)
        }
        $advB = $script:State.LastAdvice
        Add-PlayLog -Text "⚡ 夺权评估：$($advB.Headline) ($('{0:F1}%' -f $advB.WinRatePct))" -AccentHex '#34D399'
        return $true
    }

    if (-not $script:State.BottomRecorded -and -not $script:State.HandLocked -and -not $script:State.LandlordLocked) { return $false }
    $script:State.GamePhase = 'PLAYING'

    # If turn-timer arrow clearly points to Left(2) or Right(1) AND no "无牌可出" banner on Me, don't force stale advice
    if (-not $Force -and (-not $script:State.HasNoPlayBanner) -and ($script:State.ActiveTurnSeat -eq 1 -or $script:State.ActiveTurnSeat -eq 2)) {
        return $false
    }

    $lRanks = @($script:State.LiveLeftRanks)
    $rRanks = @($script:State.LiveRightRanks)
    $mRanks = @($script:State.LiveMyPlayRanks)
    $target = Resolve-ClockwiseTableTarget -LeftRanks $lRanks -RightRanks $rRanks -MyRanks $mRanks `
        -LeftSeq ([int]$script:State.LeftPlaySeq) -RightSeq ([int]$script:State.RightPlaySeq) -MySeq ([int]$script:State.MyPlaySeq)

    if ($target.WaitingOpponents -and (-not $Force) -and (-not $script:State.HasNoPlayBanner)) {
        return $false
    }

    $leaderSeat = [int]$target.LeaderSeat
    $tableCounts = $target.TableCounts
    $noPlay = [bool]$script:State.HasNoPlayBanner
    $llSeat = if ($script:State.LandlordSeat -ge 0) { [int]$script:State.LandlordSeat } else { 0 }

    $remCounts = Convert-RemainingMapToCounts15 -RemMap $script:State.Remaining
    $unplayedBot = Get-UnplayedBottomCounts15
    $playKey = "PLAY|$llSeat|$leaderSeat|$noPlay|" +
               (Get-RankSignature -CardRanks $myRanks) + "|" +
               (Get-RankSignature -CardRanks $lRanks) + "|" +
               (Get-RankSignature -CardRanks $rRanks) + "|" +
               ($remCounts -join ',') + "|$($script:State.LeftCardCount)|$($script:State.RightCardCount)"

    if (-not $Force -and $playKey -eq $script:State.LastSolvedKey) { return $false }
    $script:State.LastSolvedKey = $playKey

    if ($script:DouZero.IsLoaded) {
        $script:State.LastAdvice = $script:DouZero.SolveTurnNeural(
            $hCounts, $remCounts, $unplayedBot,
            $llSeat, $leaderSeat, $tableCounts,
            [int]$script:State.RightCardCount, [int]$script:State.LeftCardCount,
            $script:State.RightPlayedTotal, $script:State.LeftPlayedTotal,
            $script:State.LastRightMove, $script:State.LastLeftMove,
            $script:State.ActionHistory, [int]$script:State.BombsPlayed,
            $noPlay
        )
    } else {
        $script:State.LastAdvice = [DouDizhuAI]::SolveTurn(
            $hCounts, $remCounts, $unplayedBot,
            $llSeat, $leaderSeat, $tableCounts,
            [int]$script:State.RightCardCount, [int]$script:State.LeftCardCount, 50,
            $noPlay
        )
    }

    # Log deterministic endgame / critical no-play states clearly
    $adv = $script:State.LastAdvice
    if ($null -ne $adv) {
        if ($adv.Mode -eq 'WAIT') {
            Add-PlayLog -Text "⏳ $($adv.Subline)" -AccentHex '#F59E0B'
        } elseif ($adv.WinRatePct -le 0.0) {
            Add-PlayLog -Text "💀 终局必败 (0.0%)：$($adv.Subline)" -AccentHex '#F87171'
        } elseif ($adv.WinRatePct -ge 100.0) {
            Add-PlayLog -Text "🏆 终局必胜 (100.0%)：$($adv.Headline)" -AccentHex '#4ADE80'
        }
    }
    return $true
}

function Process-ScanResult {
    param($ScanRes)

    $script:State.LastScanMs = $ScanRes.ElapsedMs
    $script:State.LastFrameStatic = [bool]$ScanRes.SkippedUnchangedFrame
    if ($ScanRes.SkippedUnchangedFrame) { return $false }

    $bRanks = @(Convert-MatchListToRanks -MatchList $ScanRes.Bottom3)
    $hRanks = @(Convert-MatchListToRanks -MatchList $ScanRes.MyHand)
    $lRanks = @(Convert-MatchListToRanks -MatchList $ScanRes.LeftPlayed)
    $rRanks = @(Convert-MatchListToRanks -MatchList $ScanRes.RightPlayed)
    $mRanks = @(Convert-MatchListToRanks -MatchList $ScanRes.MyPlayed)

    $bSig = Get-RankSignature -CardRanks $bRanks
    $hSig = Get-RankSignature -CardRanks $hRanks
    $lSig = Get-RankSignature -CardRanks $lRanks
    $rSig = Get-RankSignature -CardRanks $rRanks
    $mSig = Get-RankSignature -CardRanks $mRanks

    if ($bSig -eq $script:State.PendBottomSig) { $script:State.PendBottomCnt++ } else { $script:State.PendBottomSig = $bSig; $script:State.PendBottomCnt = 1 }
    if ($hSig -eq $script:State.PendHandSig)   { $script:State.PendHandCnt++ }   else { $script:State.PendHandSig = $hSig;   $script:State.PendHandCnt = 1 }
    if ($lSig -eq $script:State.PendLeftSig)   { $script:State.PendLeftCnt++ }   else { $script:State.PendLeftSig = $lSig;   $script:State.PendLeftCnt = 1 }
    if ($rSig -eq $script:State.PendRightSig)  { $script:State.PendRightCnt++ }  else { $script:State.PendRightSig = $rSig;  $script:State.PendRightCnt = 1 }
    if ($mSig -eq $script:State.PendMyPlaySig) { $script:State.PendMyPlayCnt++ } else { $script:State.PendMyPlaySig = $mSig; $script:State.PendMyPlayCnt = 1 }

    # Stability buffers for HUD counts, Landlord badge, Turn-timer arrow, and NoPlay banner
    $detL = [int]$ScanRes.DetectedLeftCount
    $detR = [int]$ScanRes.DetectedRightCount
    $detM = [int]$ScanRes.DetectedMyCount
    if ($detL -ge 0) { if ($detL -eq $script:State.PendHudLeftVal) { $script:State.PendHudLeftCnt++ } else { $script:State.PendHudLeftVal = $detL; $script:State.PendHudLeftCnt = 1 } } else { $script:State.PendHudLeftCnt = 0 }
    if ($detR -ge 0) { if ($detR -eq $script:State.PendHudRightVal) { $script:State.PendHudRightCnt++ } else { $script:State.PendHudRightVal = $detR; $script:State.PendHudRightCnt = 1 } } else { $script:State.PendHudRightCnt = 0 }
    if ($detM -ge 0) { if ($detM -eq $script:State.PendHudMyVal) { $script:State.PendHudMyCnt++ } else { $script:State.PendHudMyVal = $detM; $script:State.PendHudMyCnt = 1 } } else { $script:State.PendHudMyCnt = 0 }

    $detLL = [int]$ScanRes.DetectedLandlordSeat
    if ($detLL -ge 0) { if ($detLL -eq $script:State.PendLandlordVal) { $script:State.PendLandlordCnt++ } else { $script:State.PendLandlordVal = $detLL; $script:State.PendLandlordCnt = 1 } } else { $script:State.PendLandlordCnt = 0 }

    $detTurn = [int]$ScanRes.ActiveTurnSeat
    if ($detTurn -eq $script:State.PendTurnVal) { $script:State.PendTurnCnt++ } else { $script:State.PendTurnVal = $detTurn; $script:State.PendTurnCnt = 1 }

    if ($ScanRes.HasNoPlayBanner) { $script:State.NoPlayStreak++ } else { $script:State.NoPlayStreak = 0 }

    # Stability buffers for Bidding Phase (StartBidder yellow flag + Left/Right bid/pass pills) & In-Game Pass Bubbles
    $detStartBid = [int]$ScanRes.StartBidderSeat
    if ($detStartBid -ge 0) {
        if ($detStartBid -eq $script:State.PendStartBidVal) { $script:State.PendStartBidCnt++ }
        else { $script:State.PendStartBidVal = $detStartBid; $script:State.PendStartBidCnt = 1 }
    } else { $script:State.PendStartBidCnt = 0 }

    $detLeftBid = [int]$ScanRes.LeftBidAction
    if ($detLeftBid -eq $script:State.PendLeftBidVal) { $script:State.PendLeftBidCnt++ }
    else { $script:State.PendLeftBidVal = $detLeftBid; $script:State.PendLeftBidCnt = 1 }

    $detRightBid = [int]$ScanRes.RightBidAction
    if ($detRightBid -eq $script:State.PendRightBidVal) { $script:State.PendRightBidCnt++ }
    else { $script:State.PendRightBidVal = $detRightBid; $script:State.PendRightBidCnt = 1 }

    if ($ScanRes.LeftPassBubble)  { $script:State.PendLeftPassBubCnt++ }  else { $script:State.PendLeftPassBubCnt = 0;  $script:State.LastLeftPassBub = $false }
    if ($ScanRes.RightPassBubble) { $script:State.PendRightPassBubCnt++ } else { $script:State.PendRightPassBubCnt = 0; $script:State.LastRightPassBub = $false }

    # Compact change-only diagnostic scan trace (0 disk writes when unchanged!)
    $diagSig = "$($script:State.GamePhase)|T=$detTurn|LL=$detLL|B=$($ScanRes.HasAnyRoleBadge)|Bid=$($ScanRes.IsBiddingButtonVisible)|SB=$detStartBid|BA=$detLeftBid,$detRightBid|PB=$($ScanRes.LeftPassBubble),$($ScanRes.RightPassBubble)|NP=$($ScanRes.HasNoPlayBanner)|Bot=$($bRanks -join '')|H=$($hRanks.Count)|L=$($lRanks -join '')|R=$($rRanks -join '')|M=$($mRanks -join '')|Hud=$detL,$detR,$detM"
    if ($diagSig -ne $script:State.LastDiagScanSig) {
        $script:State.LastDiagScanSig = $diagSig
        Write-DiagLog -Level 'SCAN' -Message "$diagSig | antiCap=$($script:State.AntiCapture) | ms=$($ScanRes.ElapsedMs)"
    }

    $changed = $false

    # ============================================================
    # AUTO NEW-GAME DETECTION (4 independent triggers -> zero manual clicks!)
    # ============================================================
    $needNewGameReason = ''

    # Trigger 1: New distinct Bottom3 cards appeared (e.g. A Q 6 -> 8 J 7)
    if ($script:State.BottomRecorded -and $bRanks.Count -eq 3 -and $script:State.PendBottomCnt -ge 2 -and $bSig -ne $script:State.BottomSigLocked) {
        $needNewGameReason = "🆕 检测到新底牌($($bRanks -join ' '))，自动开启新局"
    }
    # Trigger 2: Any seat's real HUD card count jumped UP by >= 4 cards (e.g. 1 -> 17/20)
    elseif ($script:State.HandLocked -or $script:State.GamePhase -eq 'GAME_OVER') {
        if (($detL -ge 15 -and $script:State.PendHudLeftCnt -ge 2 -and $script:State.HudLeftLocked -and ($detL - $script:State.LeftCardCount) -ge 4) -or
            ($detR -ge 15 -and $script:State.PendHudRightCnt -ge 2 -and $script:State.HudRightLocked -and ($detR - $script:State.RightCardCount) -ge 4) -or
            ($detM -ge 15 -and $script:State.PendHudMyCnt -ge 2 -and $script:State.LiveMyCount -gt 0 -and ($detM - $script:State.LiveMyCount) -ge 4)) {
            $needNewGameReason = '🆕 检测到三家余牌重置，自动开启新局'
        }
    }
    # Trigger 3: New bidding phase ("夺权" button OR yellow StartBidder flag visible with 17 cards and no role badges)
    if ($needNewGameReason -eq '' -and ($ScanRes.IsBiddingButtonVisible -or $detStartBid -ge 0) -and
        $hRanks.Count -eq 17 -and $bRanks.Count -eq 0 -and (-not $ScanRes.HasAnyRoleBadge) -and $script:State.PendHandCnt -ge 2 -and
        ($script:State.HandLocked -or $script:State.GamePhase -eq 'GAME_OVER' -or $script:State.BottomRecorded -or $script:State.LandlordLocked)) {
        $needNewGameReason = '🆕 检测到新开局发牌，进入夺权识别阶段'
    }
    # Trigger 4: Waking up from GAME_OVER — NEVER re-wake while ANY player HUD is 0 or same lingering finished board is shown!
    if ($script:State.GamePhase -eq 'GAME_OVER' -and $hRanks.Count -eq 0 -and $bRanks.Count -eq 0 -and (-not $ScanRes.HasAnyRoleBadge)) {
        $script:State.GameOverSawClear = $true
    }
    if ($needNewGameReason -eq '' -and $script:State.GamePhase -eq 'GAME_OVER') {
        $anySeatZero = ($detL -eq 0 -or $detR -eq 0 -or $detM -eq 0)
        $sameOldBot  = ($bRanks.Count -eq 3 -and $script:State.BottomSigLocked -ne '' -and $bSig -eq $script:State.BottomSigLocked)
        $isNewHandWake = ($hRanks.Count -ge 15 -and $script:State.PendHandCnt -ge 2 -and (-not $anySeatZero) -and (-not $sameOldBot) -and
                          ($hSig -ne $script:State.GameOverHandSig -or $ScanRes.IsBiddingButtonVisible -or $detStartBid -ge 0 -or $script:State.GameOverSawClear))
        $isNewBotWake  = ($bRanks.Count -eq 3 -and $script:State.PendBottomCnt -ge 2 -and (-not $anySeatZero) -and $bSig -ne $script:State.BottomSigLocked)
        if ($isNewHandWake -or $isNewBotWake) {
            $needNewGameReason = '🆕 检测到新一局开始，自动恢复工作'
        }
    }

    if ($needNewGameReason -ne '') {
        Reset-MatchState -ReasonLog $needNewGameReason
        # Carry current stable detections straight into fresh match!
        if ($hRanks.Count -gt 0) { $script:State.LiveMyHand = $hRanks; $script:State.LiveMyCount = $hRanks.Count }
        if ($bRanks.Count -eq 3) { Set-BottomCardsAuto -CardRanks $bRanks }
        if ($detLL -ge 0) { Set-LandlordSeatInternal -Seat $detLL -Force $true }
        if ($detL -ge 0) { $script:State.LeftCardCount = $detL; $script:State.PrePlayHudLeftCount = $detL; $script:State.HudLeftLocked = $true }
        if ($detR -ge 0) { $script:State.RightCardCount = $detR; $script:State.PrePlayHudRightCount = $detR; $script:State.HudRightLocked = $true }
        if ($detM -ge 0) { $script:State.LiveMyCount = $detM; $script:State.HudMyLocked = $true }
        if ($detTurn -ge 0) { $script:State.ActiveTurnSeat = $detTurn }
        if ($bRanks.Count -eq 0 -and (-not $ScanRes.HasAnyRoleBadge)) {
            $script:State.GamePhase = 'BIDDING'
            if ($detStartBid -ge 0) {
                $script:State.BidStartSeat = $detStartBid
                $sName = switch ($detStartBid) { 0 { '我' } 1 { '右家' } 2 { '左家' } default { '未知' } }
                Add-PlayLog -Text "🎲 夺权开始 · 起始夺权玩家：$sName" -AccentHex '#FDE047'
            }
            if ($detTurn -eq 0 -or $ScanRes.IsBiddingButtonVisible) {
                $script:State.BidTurnVisitsMe = 1
                $script:State.LastBidBtnVisible = [bool]$ScanRes.IsBiddingButtonVisible
            }
            if ($detLeftBid -eq 1) {
                $script:State.BidCounts[2] = 1; $script:State.BidLeader = 2; $script:State.LastLeftBidAct = 1
                Add-PlayLog -Text '◀ 左家：抢夺上位 (第1次)' -AccentHex '#FBBF24'
            } elseif ($detLeftBid -eq 2) {
                $script:State.BidPassed[2] = $true; $script:State.LastLeftBidAct = 2
                Add-PlayLog -Text '◀ 左家：放弃夺权' -AccentHex '#94A3B8'
            }
            if ($detRightBid -eq 1) {
                $script:State.BidCounts[1] = 1; $script:State.BidLeader = 1; $script:State.LastRightBidAct = 1
                Add-PlayLog -Text '▶ 右家：抢夺上位 (第1次)' -AccentHex '#FBBF24'
            } elseif ($detRightBid -eq 2) {
                $script:State.BidPassed[1] = $true; $script:State.LastRightBidAct = 2
                Add-PlayLog -Text '▶ 右家：放弃夺权' -AccentHex '#94A3B8'
            }
        }
        if (($script:State.BottomRecorded -or $script:State.LandlordLocked -or $ScanRes.HasAnyRoleBadge) -and $hRanks.Count -ge 15) {
            if ($hRanks.Count -eq 20) { Set-LandlordSeatInternal -Seat 0 -Force $true }
            Apply-BatchDeduction -CardRanks $hRanks -ActorSeat 0
            foreach ($rk in $hRanks) {
                if (-not $script:State.InitialHandMap.ContainsKey($rk)) { $script:State.InitialHandMap[$rk] = 0 }
                $script:State.InitialHandMap[$rk]++
            }
            $script:State.HandLocked = $true
            Add-PlayLog -Text "🃏 锁定初始手牌 ($($hRanks.Count)张)" -AccentHex '#94A3B8'
        }
        [void](Refresh-AISolver -IsBiddingScreen ([bool]$ScanRes.IsBiddingButtonVisible) -Force $true)
        return $true
    }

    # ============================================================
    # AUTO GAME-OVER DETECTION (Stop working automatically when match ends!)
    # ============================================================
    if ($script:State.GamePhase -eq 'GAME_OVER') {
        return $false
    }

    if ($script:State.HandLocked) {
        # Condition A: Any player's real HUD card count hits 0
        if ($detL -eq 0 -and $script:State.PendHudLeftCnt -ge 2)  { Enter-GameOverState -Reason '左家已出完手牌'; return $true }
        if ($detR -eq 0 -and $script:State.PendHudRightCnt -ge 2) { Enter-GameOverState -Reason '右家已出完手牌'; return $true }
        if ($detM -eq 0 -and $script:State.PendHudMyCnt -ge 2)    { Enter-GameOverState -Reason '我方已出完手牌'; return $true }

        # Condition B: Board cleared into settlement / lobby screen (~1.6s continuous empty board so brief ~0.7s cut-in banners never false-reset!)
        if ($hRanks.Count -eq 0 -and $bRanks.Count -eq 0 -and (-not $ScanRes.HasAnyRoleBadge) -and $detTurn -eq -1) {
            $script:State.EmptyBoardTicks++
            if ($script:State.EmptyBoardTicks -ge 18) {
                Enter-GameOverState -Reason '进入结算/离桌画面'
                return $true
            }
            return $false
        } else {
            $script:State.EmptyBoardTicks = 0
        }
    }

    # ============================================================
    # SYNC REAL-TIME TURN ARROW, NO-PLAY BANNER, HUD COUNTS & LANDLORD
    # ============================================================
    $newNoPlay = ($script:State.NoPlayStreak -ge 1)
    if ($newNoPlay -ne $script:State.HasNoPlayBanner) {
        $script:State.HasNoPlayBanner = $newNoPlay
        $changed = $true
    }

    # ============================================================
    # CLOCKWISE 2-BID BIDDING PHASE TRACKING (Me=0 -> Left=2 -> Right=1 -> Me=0)
    # Require >= 15 cards in hand (or already in BIDDING) so lobby graphics NEVER falsely trigger BIDDING!
    # ============================================================
    $inBiddingStage = ((-not $script:State.BottomRecorded) -and (-not $script:State.LandlordLocked) -and (-not $script:State.HandLocked) -and
                       $bRanks.Count -eq 0 -and (-not $ScanRes.HasAnyRoleBadge) -and
                       ($hRanks.Count -ge 15 -or ($script:State.GamePhase -eq 'BIDDING' -and ($ScanRes.IsBiddingButtonVisible -or $detStartBid -ge 0 -or $detLeftBid -gt 0 -or $detRightBid -gt 0))))
    if ($inBiddingStage) {
        if ($script:State.GamePhase -ne 'BIDDING') {
            $script:State.GamePhase = 'BIDDING'
            $changed = $true
        }

        if ($detTurn -eq 1 -or $detTurn -eq 2) { $script:State.BidSawOtherTurn = $true }

        # Lock roulette StartBidderSeat from yellow flag ▼⚑ / ◀⚑ / ▶⚑
        if ($script:State.BidStartSeat -lt 0 -and $detStartBid -ge 0 -and $script:State.PendStartBidCnt -ge 2) {
            $script:State.BidStartSeat = $detStartBid
            $sName = switch ($detStartBid) { 0 { '我' } 1 { '右家' } 2 { '左家' } default { '未知' } }
            Add-PlayLog -Text "🎲 夺权开始 · 起始夺权玩家：$sName" -AccentHex '#FDE047'
            $changed = $true
        }

        # Track Left (seat 2) bidding speech bubble ("抢夺上位" / "放弃")
        if ($script:State.PendLeftBidCnt -ge 2 -and $detLeftBid -ne $script:State.LastLeftBidAct) {
            if ($detLeftBid -eq 1) {
                if ($script:State.BidCounts[2] -eq 0 -or ($script:State.BidCounts[2] -lt 2 -and $script:State.BidLeader -ne 2)) {
                    $script:State.BidCounts[2] = [int]$script:State.BidCounts[2] + 1
                    $script:State.BidLeader = 2
                    Add-PlayLog -Text "◀ 左家：抢夺上位 (第$($script:State.BidCounts[2])次)" -AccentHex '#FBBF24'
                    $changed = $true
                }
            } elseif ($detLeftBid -eq 2 -and (-not $script:State.BidPassed[2])) {
                $script:State.BidPassed[2] = $true
                Add-PlayLog -Text '◀ 左家：放弃夺权' -AccentHex '#94A3B8'
                $changed = $true
            }
            $script:State.LastLeftBidAct = $detLeftBid
        }

        # Track Right (seat 1) bidding speech bubble ("抢夺上位" / "放弃")
        if ($script:State.PendRightBidCnt -ge 2 -and $detRightBid -ne $script:State.LastRightBidAct) {
            if ($detRightBid -eq 1) {
                if ($script:State.BidCounts[1] -eq 0 -or ($script:State.BidCounts[1] -lt 2 -and $script:State.BidLeader -ne 1)) {
                    $script:State.BidCounts[1] = [int]$script:State.BidCounts[1] + 1
                    $script:State.BidLeader = 1
                    Add-PlayLog -Text "▶ 右家：抢夺上位 (第$($script:State.BidCounts[1])次)" -AccentHex '#FBBF24'
                    $changed = $true
                }
            } elseif ($detRightBid -eq 2 -and (-not $script:State.BidPassed[1])) {
                $script:State.BidPassed[1] = $true
                Add-PlayLog -Text '▶ 右家：放弃夺权' -AccentHex '#94A3B8'
                $changed = $true
            }
            $script:State.LastRightBidAct = $detRightBid
        }

        # Track Me's bidding button edge (only count a 2nd visit AFTER another player had a turn or bid, preventing button-flicker FP!)
        $curBidBtn = [bool]$ScanRes.IsBiddingButtonVisible
        if ($curBidBtn -and (-not $script:State.LastBidBtnVisible)) {
            $oppActed = ($script:State.BidCounts[1] -gt 0 -or $script:State.BidCounts[2] -gt 0)
            if ($script:State.BidTurnVisitsMe -eq 0) {
                $script:State.BidTurnVisitsMe = 1
            } elseif ($oppActed -or $script:State.BidSawOtherTurn) {
                $script:State.BidTurnVisitsMe++
            }
            if (($script:State.BidTurnVisitsMe -ge 2 -or ($script:State.BidStartSeat -eq 0 -and $oppActed)) -and $script:State.BidCounts[0] -eq 0) {
                $script:State.BidCounts[0] = 1
                $script:State.BidLeader = 0
                Add-PlayLog -Text '⬆ 我方已夺权1次 · 进入终审（再抢必成军阀）' -AccentHex '#34D399'
                $changed = $true
            }
        }
        $script:State.LastBidBtnVisible = $curBidBtn
    }

    # Update turn-timer arrow & detect PASS transitions in clockwise order (0 -> 2 -> 1 -> 0)
    if ($script:State.PendTurnCnt -ge 2 -and $detTurn -ne $script:State.ActiveTurnSeat) {
        $oldTurn = [int]$script:State.ActiveTurnSeat
        $script:State.ActiveTurnSeat = $detTurn
        if ($script:State.GamePhase -eq 'BIDDING') {
            # If turn transitioned back to Me(0) during BIDDING after someone else bid -> infer Me bid once!
            if ($detTurn -eq 0 -and $oldTurn -ge 1) {
                $oppBidAny = ($script:State.BidCounts[1] -gt 0 -or $script:State.BidCounts[2] -gt 0)
                if (($script:State.BidTurnVisitsMe -ge 1 -or $script:State.BidStartSeat -eq 0) -and $oppBidAny -and $script:State.BidCounts[0] -eq 0) {
                    $script:State.BidCounts[0] = 1
                    $script:State.BidLeader = 0
                    Add-PlayLog -Text '⬆ 我方已夺权1次 · 进入终审（再抢必成军阀）' -AccentHex '#34D399'
                }
            }
        } elseif ($script:State.GamePhase -eq 'PLAYING') {
            if ($oldTurn -eq 2 -and ($detTurn -eq 1 -or $detTurn -eq 0) -and (-not $script:State.TurnActedLeft) -and $lRanks.Count -eq 0) {
                $script:State.ActionHistory.Add((New-Object int[] 15))
                Add-PlayLog -Text "◀ 左家放弃 (PASS) [剩$($script:State.LeftCardCount)]" -AccentHex '#94A3B8'
            } elseif ($oldTurn -eq 1 -and ($detTurn -eq 0 -or $detTurn -eq 2) -and (-not $script:State.TurnActedRight) -and $rRanks.Count -eq 0) {
                $script:State.ActionHistory.Add((New-Object int[] 15))
                Add-PlayLog -Text "▶ 右家放弃 (PASS) [剩$($script:State.RightCardCount)]" -AccentHex '#94A3B8'
            } elseif ($oldTurn -eq 0 -and ($detTurn -eq 2 -or $detTurn -eq 1) -and (-not $script:State.TurnActedMe) -and $mRanks.Count -eq 0) {
                $script:State.ActionHistory.Add((New-Object int[] 15))
                $myN = if ($script:State.LiveMyCount -gt 0) { $script:State.LiveMyCount } else { $script:State.LiveMyHand.Count }
                Add-PlayLog -Text "⬆ 我方放弃 (PASS) [剩$myN]" -AccentHex '#94A3B8'
            }
            # Trick reset: when turn returns to CurrentTableLeader, both others passed -> Free Lead!
            if ($detTurn -ge 0 -and $detTurn -eq $script:State.CurrentTableLeader) {
                $script:State.CurrentTableMove = $null
                $script:State.CurrentTableLeader = -1
            }
            # Snapshot pre-turn HUD counts when opponent's turn begins
            if ($detTurn -eq 2) {
                $script:State.TurnActedLeft = $false
                if ($script:State.HudLeftLocked) { $script:State.PrePlayHudLeftCount = $script:State.LeftCardCount }
            } elseif ($detTurn -eq 1) {
                $script:State.TurnActedRight = $false
                if ($script:State.HudRightLocked) { $script:State.PrePlayHudRightCount = $script:State.RightCardCount }
            } elseif ($detTurn -eq 0) {
                $script:State.TurnActedMe = $false
            }
        }
        $changed = $true
    }

    # In-game PASS speech bubble detection (clears stale opponent cards & logs PASS immediately!)
    if ($script:State.GamePhase -eq 'PLAYING') {
        if ($script:State.PendLeftPassBubCnt -ge 2 -and (-not $script:State.LastLeftPassBub)) {
            $script:State.LastLeftPassBub = $true
            if ([DouDizhuAI]::TotalCount($script:State.ActiveLeftCounts) -gt 0) {
                [void](Update-OpponentPlayZone -ActorSeat 2 -NewRanks @())
                $script:State.LastLeftSig = ''
            }
            if (-not $script:State.TurnActedLeft) {
                $script:State.TurnActedLeft = $true
                $script:State.ActionHistory.Add((New-Object int[] 15))
                Add-PlayLog -Text "◀ 左家放弃 (PASS) [剩$($script:State.LeftCardCount)]" -AccentHex '#94A3B8'
                $changed = $true
            }
        }
        if ($script:State.PendRightPassBubCnt -ge 2 -and (-not $script:State.LastRightPassBub)) {
            $script:State.LastRightPassBub = $true
            if ([DouDizhuAI]::TotalCount($script:State.ActiveRightCounts) -gt 0) {
                [void](Update-OpponentPlayZone -ActorSeat 1 -NewRanks @())
                $script:State.LastRightSig = ''
            }
            if (-not $script:State.TurnActedRight) {
                $script:State.TurnActedRight = $true
                $script:State.ActionHistory.Add((New-Object int[] 15))
                Add-PlayLog -Text "▶ 右家放弃 (PASS) [剩$($script:State.RightCardCount)]" -AccentHex '#94A3B8'
                $changed = $true
            }
        }
    }

    # Real-time HUD remaining counts directly from screen (preserve PrePlayHud for dual-constraint repair!)
    if ($detL -ge 0 -and $script:State.PendHudLeftCnt -ge 2) {
        if ($script:State.LeftCardCount -ne $detL -or (-not $script:State.HudLeftLocked)) {
            $wasLockedL = [bool]$script:State.HudLeftLocked
            $script:State.LeftCardCount = $detL
            $script:State.HudLeftLocked = $true
            if ((-not $wasLockedL) -or $script:State.PrePlayHudLeftCount -lt 0) {
                $script:State.PrePlayHudLeftCount = $detL
            } elseif (-not $script:State.LeftPlayHudSynced) {
                [void](Try-PostHudUpgradeOpponentPlay -ActorSeat 2)
            }
            $changed = $true
        }
    }
    if ($detR -ge 0 -and $script:State.PendHudRightCnt -ge 2) {
        if ($script:State.RightCardCount -ne $detR -or (-not $script:State.HudRightLocked)) {
            $wasLockedR = [bool]$script:State.HudRightLocked
            $script:State.RightCardCount = $detR
            $script:State.HudRightLocked = $true
            if ((-not $wasLockedR) -or $script:State.PrePlayHudRightCount -lt 0) {
                $script:State.PrePlayHudRightCount = $detR
            } elseif (-not $script:State.RightPlayHudSynced) {
                [void](Try-PostHudUpgradeOpponentPlay -ActorSeat 1)
            }
            $changed = $true
        }
    }
    if ($detM -ge 0 -and $script:State.PendHudMyCnt -ge 2) {
        $script:State.HudMyLocked = $true
        if ($script:State.LiveMyCount -ne $detM) { $script:State.LiveMyCount = $detM; $changed = $true }
    }

    # Auto-detect or auto-correct Landlord seat from green shield badge (only on an actual card table, never on lobby screens!)
    $onCardTable = ($hRanks.Count -ge 10 -or $script:State.HandLocked -or $bRanks.Count -eq 3 -or $detL -ge 0 -or $detR -ge 0 -or $detM -ge 0)
    if ($detLL -ge 0 -and $onCardTable) {
        if ((-not $script:State.LandlordLocked) -and $script:State.PendLandlordCnt -ge 2) {
            Set-LandlordSeatInternal -Seat $detLL -Force $false
            $changed = $true
        } elseif ($script:State.LandlordLocked -and $detLL -ne $script:State.LandlordSeat -and $script:State.PendLandlordCnt -ge 3) {
            Set-LandlordSeatInternal -Seat $detLL -Force $true
            $changed = $true
        }
    }

    # HUD-Count Integrity Guard on LiveMyHand: when hand is already locked at the exact HUD card count,
    # reject partial/glitched OCR counts (e.g. while pre-selecting/hovering cards) so win rate NEVER flickers!
    if ($hRanks.Count -gt 0 -and $script:State.PendHandCnt -ge 2) {
        $hudMismatch = ($script:State.HandLocked -and $script:State.HudMyLocked -and $script:State.LiveMyCount -gt 0 -and
                        $script:State.LiveMyHand.Count -eq $script:State.LiveMyCount -and
                        $hRanks.Count -ne $script:State.LiveMyCount)
        if (-not $hudMismatch) {
            $script:State.LiveMyHand = $hRanks
            if ($detM -lt 0) { $script:State.LiveMyCount = $hRanks.Count }
        }
    }

    # 1. Auto-record Bottom 3 cards
    if ((-not $script:State.BottomRecorded) -and $bRanks.Count -eq 3 -and $script:State.PendBottomCnt -ge 2) {
        Set-BottomCardsAuto -CardRanks $bRanks
        $changed = $true
    }

    # 2. Auto-lock My Hand once match starts (Bottom 3 face-up OR Landlord locked OR role badge + HUD >= 15)
    # Guard against premature 15/16-card lock during deal animation: require exact 17/20 unless Bottom3 or valid HUD confirms match started!
    $matchStarted = ($script:State.BottomRecorded -or $script:State.LandlordLocked -or ($ScanRes.HasAnyRoleBadge -and $detM -ge 15))
    $handCountReady = ($hRanks.Count -eq 17 -or $hRanks.Count -eq 20 -or ($hRanks.Count -ge 15 -and ($script:State.BottomRecorded -or $detM -ge 15)))
    if ((-not $script:State.HandLocked) -and $matchStarted -and $handCountReady -and $script:State.PendHandCnt -ge 2) {
        if ($hRanks.Count -eq 20) { Set-LandlordSeatInternal -Seat 0 -Force $true }
        Apply-BatchDeduction -CardRanks $hRanks -ActorSeat 0
        $script:State.InitialHandMap = @{}
        foreach ($rk in $hRanks) {
            if (-not $script:State.InitialHandMap.ContainsKey($rk)) { $script:State.InitialHandMap[$rk] = 0 }
            $script:State.InitialHandMap[$rk]++
        }
        $script:State.HandLocked = $true
        $script:State.GamePhase = 'PLAYING'
        $script:State.LastSolvedKey = ''
        Add-PlayLog -Text "🃏 锁定初始手牌 ($($hRanks.Count)张)" -AccentHex '#94A3B8'
        $changed = $true
    } elseif ($script:State.HandLocked -and $script:State.InitialHandMap.Count -gt 0 -and $hRanks.Count -eq 20 -and $script:State.PendHandCnt -ge 2) {
        $initTot = 0
        foreach ($v in $script:State.InitialHandMap.Values) { $initTot += [int]$v }
        if ($initTot -eq 17) {
            Set-LandlordSeatInternal -Seat 0 -Force $true
            $newMap = @{}
            foreach ($rk in $hRanks) {
                if (-not $newMap.ContainsKey($rk)) { $newMap[$rk] = 0 }
                $newMap[$rk]++
            }
            $delta = New-Object System.Collections.ArrayList
            foreach ($rk in $newMap.Keys) {
                $oldC = if ($script:State.InitialHandMap.ContainsKey($rk)) { [int]$script:State.InitialHandMap[$rk] } else { 0 }
                $diff = [int]$newMap[$rk] - $oldC
                for ($k = 0; $k -lt $diff; $k++) { [void]$delta.Add($rk) }
            }
            if ($delta.Count -gt 0 -and $delta.Count -le 3) {
                Apply-BatchDeduction -CardRanks @($delta) -ActorSeat 0
                $script:State.InitialHandMap = $newMap
                Add-PlayLog -Text "🃏 补扣军阀底牌：$($delta -join ' ') (20张)" -AccentHex '#A7F3D0'
                $changed = $true
            }
        }
    }

    # 3. Track My Played cards (ONLY after match started — prevents lobby/deal-animation flying cards logging as MyPlayed!)
    $canTrackPlays = ($script:State.HandLocked -or $script:State.BottomRecorded -or $script:State.LandlordLocked) -and ($script:State.GamePhase -ne 'BIDDING')
    if ($canTrackPlays -and $script:State.PendMyPlayCnt -ge 2 -and $mSig -ne $script:State.LastMyPlaySig) {
        $isBottomFlyIn = ($script:State.LandlordSeat -eq 0 -and $script:State.HudMyLocked -and $script:State.LiveMyCount -eq 20)
        if ($mRanks.Count -gt 0 -and (-not $isBottomFlyIn)) {
            $repMe = Repair-ObservedOpponentPlay -ActorSeat 0 -RawRanks $mRanks -HudDelta 0
            $finalMeRanks = [string[]]$repMe.Ranks
            $mc15 = [DouDizhuAI]::RanksToCounts($finalMeRanks)
            $pmMe = [DouDizhuAI]::ParsePlayedCards($mc15)
            if ($pmMe.IsValid) {
                if (Test-IsBombOrRocket -Counts15 $mc15) { $script:State.BombsPlayed++ }
                $script:State.ActionHistory.Add($mc15)
                Mark-PlayedBottomCardsIfLandlord -CardRanks $finalMeRanks -ActorSeat 0
                $script:State.CurrentTableMove = $pmMe
                $script:State.CurrentTableLeader = 0
                $script:State.TurnActedMe = $true
                $script:State.PlaySeqCounter++; $script:State.MyPlaySeq = $script:State.PlaySeqCounter
                # Cross-turn sync: freeze empty opponent PrePlayHud baselines when Me plays
                if ($script:State.HudLeftLocked -and [DouDizhuAI]::TotalCount($script:State.ActiveLeftCounts) -eq 0) {
                    $script:State.PrePlayHudLeftCount = $script:State.LeftCardCount
                }
                if ($script:State.HudRightLocked -and [DouDizhuAI]::TotalCount($script:State.ActiveRightCounts) -eq 0) {
                    $script:State.PrePlayHudRightCount = $script:State.RightCardCount
                }
                $myN = if ($script:State.LiveMyCount -gt 0) { $script:State.LiveMyCount } else { $script:State.LiveMyHand.Count }
                $repMeTag = if ($repMe.Repaired) { "·$($repMe.Reason)" } else { '' }
                Add-PlayLog -Text "⬆ 我方出牌：$(Format-MoveLogSummary -Counts15 $mc15)$repMeTag [剩$myN]" -AccentHex '#6EE7B7'
                $script:State.LiveMyPlayRanks = $finalMeRanks
                $script:State.LastMyPlaySig = $mSig
                $changed = $true
            }
        } elseif ($mRanks.Count -eq 0) {
            $script:State.LiveMyPlayRanks = @()
            $script:State.LastMyPlaySig = ''
        }
    }

    # 4. Left & Right Opponent Played Cards (ONLY after match started; dedup-safe against flicker)
    if ($canTrackPlays) {
        if ($script:State.PendLeftCnt -ge 2 -and $lSig -ne $script:State.LastLeftSig) {
            if (Update-OpponentPlayZone -ActorSeat 2 -NewRanks $lRanks) { $changed = $true }
            $script:State.LastLeftSig = $lSig
        }
        if ($script:State.PendRightCnt -ge 2 -and $rSig -ne $script:State.LastRightSig) {
            if (Update-OpponentPlayZone -ActorSeat 1 -NewRanks $rRanks) { $changed = $true }
            $script:State.LastRightSig = $rSig
        }
    }

    # 5. Run DouZero Solver
    if (Refresh-AISolver -IsBiddingScreen ([bool]$ScanRes.IsBiddingButtonVisible) -Force $false) {
        $changed = $true
    }

    return $changed
}

# ============================================================
# Native WindowChrome V6.2 WPF XAML Layout (Hardware Smooth Resize + Proportional Viewbox)
# ============================================================
$xamlString = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        xmlns:shell="clr-namespace:System.Windows.Shell;assembly=PresentationFramework"
        Title="环带斗牌求解器"
        Width="610"
        Height="290"
        MinWidth="380"
        MinHeight="22"
        WindowStyle="None"
        AllowsTransparency="False"
        Background="#0B1220"
        Topmost="True"
        ResizeMode="CanResize"
        ShowInTaskbar="True"
        UseLayoutRounding="True"
        TextOptions.TextFormattingMode="Ideal"
        FontFamily="Microsoft YaHei UI, Segoe UI">
    <shell:WindowChrome.WindowChrome>
        <shell:WindowChrome CaptionHeight="0"
                            ResizeBorderThickness="6"
                            CornerRadius="0"
                            GlassFrameThickness="0"
                            UseAeroCaptionButtons="False"/>
    </shell:WindowChrome.WindowChrome>
    <Window.Resources>
        <Style x:Key="TopBtn" TargetType="Button">
            <Setter Property="Background" Value="#1E293B"/>
            <Setter Property="Foreground" Value="#CBD5E1"/>
            <Setter Property="BorderBrush" Value="#334155"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="6,2"/>
            <Setter Property="FontSize" Value="10.5"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Focusable" Value="False"/>
            <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="5" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="bd" Property="Background" Value="#334155"/>
                                <Setter Property="Foreground" Value="#F8FAFC"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Dark Glassmorphic ScrollBar (matching Endfield obsidian/cyan theme) -->
        <Style x:Key="DarkScrollLineBtn" TargetType="RepeatButton">
            <Setter Property="Focusable" Value="False"/>
            <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Height" Value="12"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="RepeatButton">
                        <Border x:Name="bd" Background="Transparent" CornerRadius="3.5" Margin="1,0.5">
                            <Path x:Name="arrow" Data="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}"
                                  Stroke="#64748B" StrokeThickness="1.5" StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round"
                                  HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="bd" Property="Background" Value="#1E293B"/>
                                <Setter TargetName="arrow" Property="Stroke" Value="#38BDF8"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="bd" Property="Background" Value="#334155"/>
                                <Setter TargetName="arrow" Property="Stroke" Value="#BAE6FD"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="DarkScrollPageBtn" TargetType="RepeatButton">
            <Setter Property="Focusable" Value="False"/>
            <Setter Property="IsTabStop" Value="False"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="RepeatButton">
                        <Border Background="Transparent"/>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="DarkScrollThumb" TargetType="Thumb">
            <Setter Property="Focusable" Value="False"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Thumb">
                        <Border x:Name="thumbBd" Background="#334155" CornerRadius="3" Margin="1.5,1" MinHeight="10"/>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="thumbBd" Property="Background">
                                    <Setter.Value>
                                        <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                                            <GradientStop Color="#38BDF8" Offset="0"/>
                                            <GradientStop Color="#818CF8" Offset="1"/>
                                        </LinearGradientBrush>
                                    </Setter.Value>
                                </Setter>
                            </Trigger>
                            <Trigger Property="IsDragging" Value="True">
                                <Setter TargetName="thumbBd" Property="Background" Value="#7DD3FC"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="ScrollBar">
            <Setter Property="Width" Value="13"/>
            <Setter Property="MinWidth" Value="13"/>
            <Setter Property="Background" Value="#121C2E"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ScrollBar">
                        <Border Background="{TemplateBinding Background}" BorderBrush="#1E293B" BorderThickness="1" CornerRadius="5.5" Margin="2,0,0,0">
                            <Grid SnapsToDevicePixels="True">
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="Auto"/>
                                    <RowDefinition Height="*"/>
                                    <RowDefinition Height="Auto"/>
                                </Grid.RowDefinitions>
                                <RepeatButton Grid.Row="0" Style="{StaticResource DarkScrollLineBtn}" Command="ScrollBar.LineUpCommand" Tag="M 0,3.5 L 3,0.5 L 6,3.5"/>
                                <Track x:Name="PART_Track" Grid.Row="1" IsDirectionReversed="True">
                                    <Track.DecreaseRepeatButton>
                                        <RepeatButton Style="{StaticResource DarkScrollPageBtn}" Command="ScrollBar.PageUpCommand"/>
                                    </Track.DecreaseRepeatButton>
                                    <Track.Thumb>
                                        <Thumb Style="{StaticResource DarkScrollThumb}"/>
                                    </Track.Thumb>
                                    <Track.IncreaseRepeatButton>
                                        <RepeatButton Style="{StaticResource DarkScrollPageBtn}" Command="ScrollBar.PageDownCommand"/>
                                    </Track.IncreaseRepeatButton>
                                </Track>
                                <RepeatButton Grid.Row="2" Style="{StaticResource DarkScrollLineBtn}" Command="ScrollBar.LineDownCommand" Tag="M 0,0.5 L 3,3.5 L 6,0.5"/>
                            </Grid>
                        </Border>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Modern Sleek Pill Toggle Switch (for Anti-Capture) -->
        <Style x:Key="ModernToggle" TargetType="CheckBox">
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Focusable" Value="False"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="CheckBox">
                        <Border x:Name="track" Width="30" Height="15" CornerRadius="7.5"
                                Background="#1E293B" BorderBrush="#334155" BorderThickness="1"
                                SnapsToDevicePixels="True">
                            <Grid>
                                <Ellipse x:Name="knob" Width="11" Height="11" Fill="#94A3B8"
                                         HorizontalAlignment="Left" VerticalAlignment="Center" Margin="1.5,0,0,0"/>
                            </Grid>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsChecked" Value="True">
                                <Setter TargetName="track" Property="BorderBrush" Value="#38BDF8"/>
                                <Setter TargetName="track" Property="Background">
                                    <Setter.Value>
                                        <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                                            <GradientStop Color="#0EA5E9" Offset="0"/>
                                            <GradientStop Color="#6366F1" Offset="1"/>
                                        </LinearGradientBrush>
                                    </Setter.Value>
                                </Setter>
                                <Setter TargetName="knob" Property="HorizontalAlignment" Value="Right"/>
                                <Setter TargetName="knob" Property="Margin" Value="0,0,1.5,0"/>
                                <Setter TargetName="knob" Property="Fill" Value="#F8FAFC"/>
                            </Trigger>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="track" Property="BorderBrush" Value="#7DD3FC"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Modern Sleek Dark-Glass Opacity Slider -->
        <Style x:Key="ModernSlider" TargetType="Slider">
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="IsMoveToPointEnabled" Value="True"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Slider">
                        <Grid VerticalAlignment="Center" Height="16">
                            <Border Height="4" CornerRadius="2" Background="#1E293B"
                                    BorderBrush="#334155" BorderThickness="0.6" VerticalAlignment="Center"/>
                            <Track x:Name="PART_Track" VerticalAlignment="Center">
                                <Track.DecreaseRepeatButton>
                                    <RepeatButton Command="Slider.DecreaseLarge" Focusable="False">
                                        <RepeatButton.Template>
                                            <ControlTemplate TargetType="RepeatButton">
                                                <Border Height="4" CornerRadius="2,0,0,2" VerticalAlignment="Center">
                                                    <Border.Background>
                                                        <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                                                            <GradientStop Color="#0EA5E9" Offset="0"/>
                                                            <GradientStop Color="#38BDF8" Offset="0.6"/>
                                                            <GradientStop Color="#818CF8" Offset="1"/>
                                                        </LinearGradientBrush>
                                                    </Border.Background>
                                                </Border>
                                            </ControlTemplate>
                                        </RepeatButton.Template>
                                    </RepeatButton>
                                </Track.DecreaseRepeatButton>
                                <Track.IncreaseRepeatButton>
                                    <RepeatButton Command="Slider.IncreaseLarge" Focusable="False">
                                        <RepeatButton.Template>
                                            <ControlTemplate TargetType="RepeatButton">
                                                <Border Height="4" Background="Transparent"/>
                                            </ControlTemplate>
                                        </RepeatButton.Template>
                                    </RepeatButton>
                                </Track.IncreaseRepeatButton>
                                <Track.Thumb>
                                    <Thumb Focusable="False">
                                        <Thumb.Template>
                                            <ControlTemplate TargetType="Thumb">
                                                <Grid Width="14" Height="14">
                                                    <Ellipse x:Name="halo" Width="14" Height="14" Fill="#38BDF8" Opacity="0.0"/>
                                                    <Ellipse x:Name="dot" Width="10" Height="10" Fill="#F8FAFC"
                                                             Stroke="#38BDF8" StrokeThickness="1.8"/>
                                                </Grid>
                                                <ControlTemplate.Triggers>
                                                    <Trigger Property="IsMouseOver" Value="True">
                                                        <Setter TargetName="halo" Property="Opacity" Value="0.32"/>
                                                        <Setter TargetName="dot" Property="Width" Value="11.5"/>
                                                        <Setter TargetName="dot" Property="Height" Value="11.5"/>
                                                        <Setter TargetName="dot" Property="Stroke" Value="#7DD3FC"/>
                                                    </Trigger>
                                                    <Trigger Property="IsDragging" Value="True">
                                                        <Setter TargetName="halo" Property="Opacity" Value="0.50"/>
                                                        <Setter TargetName="dot" Property="Fill" Value="#E0F2FE"/>
                                                    </Trigger>
                                                </ControlTemplate.Triggers>
                                            </ControlTemplate>
                                        </Thumb.Template>
                                    </Thumb>
                                </Track.Thumb>
                            </Track>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <Viewbox Stretch="Uniform" HorizontalAlignment="Stretch" VerticalAlignment="Stretch">
        <Border x:Name="RootCard" Width="610"
                Background="#0B1220" BorderBrush="#3B5278" BorderThickness="1.2">

        <StackPanel>
            <!-- ==================== CLEAN TOP HEADER ==================== -->
            <Border x:Name="HeaderBar" Background="#131E33"
                    Padding="9,6" BorderBrush="#24344F" BorderThickness="0,0,0,1" Cursor="SizeAll">
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>

                    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                        <Border x:Name="StatusDot" Width="8" Height="8" CornerRadius="4" Background="#10B981" Margin="0,0,6,0"/>
                        <TextBlock x:Name="TitleText" Text="环带斗牌求解器"
                                   Foreground="#F8FAFC" FontWeight="Bold" FontSize="12" VerticalAlignment="Center"/>
                        <Border x:Name="BadgeLandlord" Background="#1E293B" BorderBrush="#334155"
                                BorderThickness="1" CornerRadius="5" Padding="6,1" Margin="7,0,0,0" VerticalAlignment="Center">
                            <TextBlock x:Name="TxtLandlord" Text="军阀:识别中" Foreground="#94A3B8" FontSize="10.5" FontWeight="Bold"/>
                        </Border>
                        <Border x:Name="BadgeTurn" Background="#1E293B" BorderBrush="#334155"
                                BorderThickness="1" CornerRadius="5" Padding="6,1" Margin="5,0,0,0" VerticalAlignment="Center">
                            <TextBlock x:Name="TxtTurn" Text="待机" Foreground="#94A3B8" FontSize="10.5" FontWeight="Bold"/>
                        </Border>
                        <Border Background="#1E293B" BorderBrush="#334155"
                                BorderThickness="1" CornerRadius="5" Padding="5,1" Margin="5,0,0,0" VerticalAlignment="Center">
                            <TextBlock x:Name="TxtRemTotal" Text="外牌 54" Foreground="#38BDF8" FontSize="10.5" FontWeight="SemiBold"/>
                        </Border>
                        <TextBlock x:Name="MiniSummaryText" Text="" Visibility="Collapsed"
                                   Foreground="#FDE047" FontWeight="Bold" FontSize="11"
                                   Margin="7,0,0,0" VerticalAlignment="Center"/>
                    </StackPanel>

                    <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                        <Button x:Name="BtnNewGame" Content="新局" Style="{StaticResource TopBtn}"
                                Background="#1D3557" BorderBrush="#3B82F6" Foreground="#EFF6FF"
                                FontWeight="Bold" Margin="0,0,4,0" ToolTip="通常会自动检测新局，必要时可手动重置"/>
                        <Button x:Name="BtnCollapse" Content="收起" Style="{StaticResource TopBtn}" Margin="0,0,4,0"/>
                        <Button x:Name="BtnClose" Content="✕" Style="{StaticResource TopBtn}" Foreground="#F87171"/>
                    </StackPanel>
                </Grid>
            </Border>

            <!-- ==================== MAIN BODY ==================== -->
            <StackPanel x:Name="MainBody" Margin="9,7,9,8">

                <!-- 1. AI Solver Hero Card -->
                <Border Background="#121C2E" BorderBrush="#2E456B" BorderThickness="1.2"
                        CornerRadius="9" Padding="10,7" Margin="0,0,0,6">
                    <Grid>
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="136"/>
                            <ColumnDefinition Width="10"/>
                            <ColumnDefinition Width="*"/>
                        </Grid.ColumnDefinitions>

                        <StackPanel Grid.Column="0" VerticalAlignment="Center">
                            <StackPanel Orientation="Horizontal" VerticalAlignment="Bottom">
                                <TextBlock Text="胜率" Foreground="#94A3B8" FontSize="10.5" VerticalAlignment="Bottom" Margin="0,0,5,3"/>
                                <TextBlock x:Name="TxtWinRate" Text="--%" Foreground="#34D399" FontSize="24" FontWeight="Bold"/>
                            </StackPanel>
                            <Border Height="6" CornerRadius="3" Background="#1E293B" ClipToBounds="True" Margin="0,3,0,4">
                                <Grid>
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition x:Name="ColWin" Width="50*"/>
                                        <ColumnDefinition x:Name="ColLose" Width="50*"/>
                                    </Grid.ColumnDefinitions>
                                    <Border x:Name="BarWinFill" Grid.Column="0" Background="#10B981"/>
                                    <Border Grid.Column="1" Background="#334155"/>
                                </Grid>
                            </Border>
                            <TextBlock x:Name="TxtSeatCounts" Text="左17 · 右17 · 我--"
                                       Foreground="#94A3B8" FontSize="10" TextTrimming="CharacterEllipsis"/>
                        </StackPanel>

                        <Border Grid.Column="1" Width="1" Background="#24344F" HorizontalAlignment="Center" Margin="0,2"/>

                        <StackPanel Grid.Column="2" VerticalAlignment="Center">
                            <Grid Margin="0,0,0,3">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>
                                <Border x:Name="BadgeReason" Grid.Column="0" Background="#1E3A5F" BorderBrush="#38BDF8"
                                        BorderThickness="1" CornerRadius="4" Padding="5,1" Margin="0,0,7,0">
                                    <TextBlock x:Name="TxtReasonTag" Text="🤖 待机等待开局"
                                               Foreground="#BAE6FD" FontSize="10" FontWeight="Bold"/>
                                </Border>
                                <TextBlock x:Name="TxtTelemetry" Grid.Column="2" Text="自动锁窗口"
                                           Foreground="#64748B" FontSize="9.8" VerticalAlignment="Center"/>
                            </Grid>

                            <TextBlock x:Name="TxtAiHeadline" Text="等待发牌或翻底牌，全自动识别并求解"
                                       Foreground="#FDE047" FontSize="15.5" FontWeight="Bold" TextTrimming="CharacterEllipsis"/>
                            <TextBlock x:Name="TxtAiSubline" Text="顺时针：我 → 左家 → 右家 → 我 · 终局自动待机 · 下局自动重置"
                                       Foreground="#CBD5E1" FontSize="10.5" TextTrimming="CharacterEllipsis" Margin="0,2,0,0"/>
                        </StackPanel>
                    </Grid>
                </Border>

                <!-- 2. Read-Only 15-Column Outer Card Strip -->
                <UniformGrid x:Name="CardStripGrid" Columns="15" Margin="0,0,0,6"/>

                <!-- 3. Bomb/Missing Summary + Landlord Bottom 3 Cards -->
                <Border Background="#131C2D" BorderBrush="#23324A" BorderThickness="1"
                        CornerRadius="7" Padding="8,4.5" Margin="0,0,0,6">
                    <Grid>
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>

                        <TextBlock x:Name="TxtBombAlert" Grid.Column="0" Text="潜在炸弹：--"
                                   Foreground="#FBBF24" FontSize="10.2" FontWeight="SemiBold"
                                   VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>

                        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="8,0,0,0">
                            <TextBlock Text="底牌：" Foreground="#64748B" FontSize="10" VerticalAlignment="Center"/>
                            <TextBlock x:Name="TxtBottomEmpty" Text="未翻" Foreground="#475569" FontSize="10" VerticalAlignment="Center"/>
                            <StackPanel x:Name="BottomChipsHost" Orientation="Horizontal" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Grid>
                </Border>

                <!-- 4. Lyric-Style 2-Line Scrolling Play Log (Scrollable / Expandable) + Sleek Opacity Slider -->
                <Border Background="#0E1726" BorderBrush="#23324A" BorderThickness="1" CornerRadius="7" Padding="7,4">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="Auto"/>
                        </Grid.RowDefinitions>

                        <Grid Grid.Row="0" Margin="0,0,0,3">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                                <TextBlock Text="出牌识别日志" Foreground="#64748B" FontSize="9.8" FontWeight="SemiBold" VerticalAlignment="Center"/>
                                <TextBlock Text="（滚轮可回看全部）" Foreground="#475569" FontSize="9.5" VerticalAlignment="Center"/>
                            </StackPanel>
                            <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                                <StackPanel Orientation="Horizontal" VerticalAlignment="Center" Margin="0,0,8,0"
                                            ToolTip="设计初衷：防视觉自遮挡（常态推荐开启），抓屏可穿透本界面直接看牌，可任意叠放&#x0a;关闭后录屏/截图可见本窗口，但请将其拖到或缩放到不遮盖底牌、出牌区与手牌的位置">
                                    <TextBlock Text="防录屏" Foreground="#64748B" FontSize="9.5" VerticalAlignment="Center" Margin="0,0,4,0"/>
                                    <CheckBox x:Name="ChkAntiCapture" Style="{StaticResource ModernToggle}" IsChecked="True" VerticalAlignment="Center"/>
                                </StackPanel>
                                <Button x:Name="BtnExpandLog" Content="展开" Style="{StaticResource TopBtn}"
                                        Padding="5,0.5" FontSize="9.5" Margin="0,0,6,0"/>
                                <Button x:Name="BtnExportLog" Content="日志" Style="{StaticResource TopBtn}"
                                        Padding="5,0.5" FontSize="9.5" Margin="0,0,8,0"
                                        ToolTip="一键导出脱敏诊断报告到桌面（不含个人用户名/截图/UID），可直接拖进 GitHub Issue 或 B 站私信反馈问题"/>
                                <TextBlock Text="透明" Foreground="#64748B" FontSize="9.5" VerticalAlignment="Center" Margin="0,0,4,0"/>
                                <Slider x:Name="SliderOpacity" Style="{StaticResource ModernSlider}"
                                        Width="66" Minimum="0.35" Maximum="1.0" Value="0.92" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtOpacityPct" Text="92%" Foreground="#94A3B8" FontSize="9.5" Width="28" TextAlignment="Right" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Grid>

                        <ListBox x:Name="LogListBox" Grid.Row="1"
                                 Height="42"
                                 Background="Transparent"
                                 BorderThickness="0"
                                 ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                                 ScrollViewer.VerticalScrollBarVisibility="Auto"
                                 ScrollViewer.CanContentScroll="False"
                                 Padding="0">
                            <ListBox.ItemContainerStyle>
                                <Style TargetType="ListBoxItem">
                                    <Setter Property="Padding" Value="0,1"/>
                                    <Setter Property="Margin" Value="0"/>
                                    <Setter Property="Focusable" Value="False"/>
                                    <Setter Property="Template">
                                        <Setter.Value>
                                            <ControlTemplate TargetType="ListBoxItem">
                                                <ContentPresenter/>
                                            </ControlTemplate>
                                        </Setter.Value>
                                    </Setter>
                                </Style>
                            </ListBox.ItemContainerStyle>
                            <ListBox.ItemTemplate>
                                <DataTemplate>
                                    <Grid Height="19">
                                        <Grid.ColumnDefinitions>
                                            <ColumnDefinition Width="52"/>
                                            <ColumnDefinition Width="*"/>
                                        </Grid.ColumnDefinitions>
                                        <TextBlock Grid.Column="0" Text="{Binding Time}" Foreground="#475569" FontSize="10" VerticalAlignment="Center"/>
                                        <TextBlock Grid.Column="1" Text="{Binding Message}" Foreground="{Binding Color}" FontWeight="{Binding Weight}"
                                                   FontSize="10.5" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
                                    </Grid>
                                </DataTemplate>
                            </ListBox.ItemTemplate>
                        </ListBox>
                    </Grid>
                </Border>

            </StackPanel>
        </StackPanel>
        </Border>
    </Viewbox>
</Window>
'@

[xml]$xamlXml = $xamlString
$xmlReader = New-Object System.Xml.XmlNodeReader $xamlXml
$script:Window = [System.Windows.Markup.XamlReader]::Load($xmlReader)
if ($script:IsStandaloneExe) {
    try {
        $winIcon = [HuandaiAppHost]::LoadWindowIcon()
        if ($null -ne $winIcon) { $script:Window.Icon = $winIcon }
    } catch {}
}

$script:UI = @{}
$names = @(
    'RootCard', 'HeaderBar', 'StatusDot', 'TitleText', 'BadgeLandlord', 'TxtLandlord', 'BadgeTurn', 'TxtTurn',
    'TxtRemTotal', 'MiniSummaryText', 'BtnNewGame', 'BtnCollapse', 'BtnClose',
    'MainBody', 'TxtWinRate', 'ColWin', 'ColLose', 'BarWinFill', 'TxtSeatCounts',
    'BadgeReason', 'TxtReasonTag', 'TxtTelemetry', 'TxtAiHeadline', 'TxtAiSubline',
    'CardStripGrid', 'TxtBombAlert',
    'TxtBottomEmpty', 'BottomChipsHost',
    'ChkAntiCapture', 'BtnExpandLog', 'BtnExportLog', 'SliderOpacity', 'TxtOpacityPct', 'LogListBox'
)
foreach ($n in $names) {
    $c = $script:Window.FindName($n)
    if ($null -eq $c) { throw "Missing XAML element: $n" }
    $script:UI[$n] = $c
}
$script:UI['LogListBox'].ItemsSource = $script:LogEntries

$script:BrushCache = @{}
function Get-Brush {
    param([string]$Hex)
    if (-not $script:BrushCache.ContainsKey($Hex)) {
        $bc = New-Object System.Windows.Media.BrushConverter
        $b = $bc.ConvertFromString($Hex)
        $b.Freeze()
        $script:BrushCache[$Hex] = $b
    }
    return $script:BrushCache[$Hex]
}

$script:CardBorders = @{}
$script:CardRankLabels = @{}
$script:CardCountLabels = @{}

function Initialize-CardStrip {
    $script:UI['CardStripGrid'].Children.Clear()
    foreach ($rank in $script:Ranks) {
        $bd = New-Object System.Windows.Controls.Border
        $bd.Margin = New-Object System.Windows.Thickness(1.5, 0, 1.5, 0)
        $bd.Height = 40
        $bd.CornerRadius = New-Object System.Windows.CornerRadius(5)
        $bd.BorderThickness = New-Object System.Windows.Thickness(1.0)
        $bd.Background = Get-Brush '#1E293B'
        $bd.BorderBrush = Get-Brush '#334155'

        $grid = New-Object System.Windows.Controls.Grid
        $r1 = New-Object System.Windows.Controls.RowDefinition; $r1.Height = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
        $r2 = New-Object System.Windows.Controls.RowDefinition; $r2.Height = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
        [void]$grid.RowDefinitions.Add($r1); [void]$grid.RowDefinitions.Add($r2)

        $lblRank = New-Object System.Windows.Controls.TextBlock
        $lblRank.Text = $rank
        $lblRank.FontSize = if ($rank -eq '10') { 11 } else { 12 }
        $lblRank.FontWeight = 'Bold'
        $lblRank.HorizontalAlignment = 'Center'; $lblRank.VerticalAlignment = 'Center'
        [System.Windows.Controls.Grid]::SetRow($lblRank, 0)

        $lblCnt = New-Object System.Windows.Controls.TextBlock
        $lblCnt.Text = if ($rank -eq '大' -or $rank -eq '小') { '1' } else { '4' }
        $lblCnt.FontSize = 12.5; $lblCnt.FontWeight = 'Bold'
        $lblCnt.HorizontalAlignment = 'Center'; $lblCnt.VerticalAlignment = 'Center'
        [System.Windows.Controls.Grid]::SetRow($lblCnt, 1)

        [void]$grid.Children.Add($lblRank); [void]$grid.Children.Add($lblCnt)
        $bd.Child = $grid

        $script:CardBorders[$rank] = $bd
        $script:CardRankLabels[$rank] = $lblRank
        $script:CardCountLabels[$rank] = $lblCnt
        [void]$script:UI['CardStripGrid'].Children.Add($bd)
    }
}

function Render-BottomChips {
    $hostPanel = $script:UI['BottomChipsHost']
    $hostPanel.Children.Clear()
    if ($script:State.BottomCards.Count -eq 0) {
        $script:UI['TxtBottomEmpty'].Visibility = [System.Windows.Visibility]::Visible
        return
    }
    $script:UI['TxtBottomEmpty'].Visibility = [System.Windows.Visibility]::Collapsed
    foreach ($item in $script:State.BottomCards) {
        $bd = New-Object System.Windows.Controls.Border
        $bd.Margin = New-Object System.Windows.Thickness(2.5, 0, 0, 0)
        $bd.CornerRadius = New-Object System.Windows.CornerRadius(4)
        $bd.Padding = New-Object System.Windows.Thickness(5, 0.5, 5, 0.5)
        $bd.BorderThickness = New-Object System.Windows.Thickness(1)

        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = $item.Rank; $tb.FontSize = 10; $tb.FontWeight = 'Bold'
        if ($item.Played) {
            $bd.Background = Get-Brush '#1E293B'; $bd.BorderBrush = Get-Brush '#334155'
            $tb.Foreground = Get-Brush '#64748B'
            $tb.TextDecorations = [System.Windows.TextDecorations]::Strikethrough
        } else {
            $bd.Background = Get-Brush '#3B1F0B'; $bd.BorderBrush = Get-Brush '#F59E0B'
            $tb.Foreground = Get-Brush '#FDE68A'
        }
        $bd.Child = $tb
        [void]$hostPanel.Children.Add($bd)
    }
}

function Update-UI {
    $info = Get-BoardAnalysis -Remaining $script:State.Remaining
    $script:UI['TxtRemTotal'].Text = "外牌 $($info.TotalRemaining)"

    # Status dot
    $dotColor = if ($script:State.GameMinimized) { '#64748B' }
                elseif ($script:State.GamePhase -eq 'GAME_OVER') { '#F59E0B' }
                elseif ($script:State.TargetLabel -like 'Endfield*') { '#10B981' }
                else { '#38BDF8' }
    $script:UI['StatusDot'].Background = Get-Brush $dotColor

    # Landlord / Bidding phase badge
    if ($script:State.GamePhase -eq 'BIDDING' -and [int]$script:State.LandlordSeat -lt 0) {
        $script:UI['TxtLandlord'].Text = '夺权阶段'
        $script:UI['BadgeLandlord'].Background = Get-Brush '#172554'; $script:UI['BadgeLandlord'].BorderBrush = Get-Brush '#38BDF8'; $script:UI['TxtLandlord'].Foreground = Get-Brush '#BAE6FD'
    } else {
        switch ([int]$script:State.LandlordSeat) {
            0 { $script:UI['TxtLandlord'].Text = '军阀:我';   $script:UI['BadgeLandlord'].Background = Get-Brush '#064E3B'; $script:UI['BadgeLandlord'].BorderBrush = Get-Brush '#10B981'; $script:UI['TxtLandlord'].Foreground = Get-Brush '#A7F3D0' }
            1 { $script:UI['TxtLandlord'].Text = '军阀:右家'; $script:UI['BadgeLandlord'].Background = Get-Brush '#422006'; $script:UI['BadgeLandlord'].BorderBrush = Get-Brush '#EAB308'; $script:UI['TxtLandlord'].Foreground = Get-Brush '#FEF08A' }
            2 { $script:UI['TxtLandlord'].Text = '军阀:左家'; $script:UI['BadgeLandlord'].Background = Get-Brush '#422006'; $script:UI['BadgeLandlord'].BorderBrush = Get-Brush '#EAB308'; $script:UI['TxtLandlord'].Foreground = Get-Brush '#FEF08A' }
            default { $script:UI['TxtLandlord'].Text = '军阀:待识别'; $script:UI['BadgeLandlord'].Background = Get-Brush '#1E293B'; $script:UI['BadgeLandlord'].BorderBrush = Get-Brush '#334155'; $script:UI['TxtLandlord'].Foreground = Get-Brush '#94A3B8' }
        }
    }

    # Turn-arrow badge
    if ($script:State.GamePhase -eq 'GAME_OVER') {
        $script:UI['TxtTurn'].Text = '已结束'
        $script:UI['BadgeTurn'].Background = Get-Brush '#3B1F0B'; $script:UI['BadgeTurn'].BorderBrush = Get-Brush '#F59E0B'; $script:UI['TxtTurn'].Foreground = Get-Brush '#FDE68A'
    } else {
        switch ([int]$script:State.ActiveTurnSeat) {
            0 { $script:UI['TxtTurn'].Text = '⬇ 轮到我';   $script:UI['BadgeTurn'].Background = Get-Brush '#065F46'; $script:UI['BadgeTurn'].BorderBrush = Get-Brush '#34D399'; $script:UI['TxtTurn'].Foreground = Get-Brush '#ECFDF5' }
            2 { $script:UI['TxtTurn'].Text = '◀ 轮到左家'; $script:UI['BadgeTurn'].Background = Get-Brush '#1E293B'; $script:UI['BadgeTurn'].BorderBrush = Get-Brush '#F59E0B'; $script:UI['TxtTurn'].Foreground = Get-Brush '#FDE047' }
            1 { $script:UI['TxtTurn'].Text = '▶ 轮到右家'; $script:UI['BadgeTurn'].Background = Get-Brush '#1E293B'; $script:UI['BadgeTurn'].BorderBrush = Get-Brush '#38BDF8'; $script:UI['TxtTurn'].Foreground = Get-Brush '#BAE6FD' }
            default { $script:UI['TxtTurn'].Text = '过场/待机'; $script:UI['BadgeTurn'].Background = Get-Brush '#1E293B'; $script:UI['BadgeTurn'].BorderBrush = Get-Brush '#334155'; $script:UI['TxtTurn'].Foreground = Get-Brush '#94A3B8' }
        }
    }

    $myShown = if ($script:State.LiveMyCount -gt 0) { $script:State.LiveMyCount }
               elseif ($script:State.LiveMyHand.Count -gt 0) { $script:State.LiveMyHand.Count }
               else { 0 }

    $msTag = if ($script:State.LastScanMs -gt 0) { " · $($script:State.LastScanMs)ms" } else { '' }
    $script:UI['TxtTelemetry'].Text = "$($script:State.TargetLabel)$msTag"

    # Hero Card
    $adv = $script:State.LastAdvice
    if ($script:State.GamePhase -eq 'GAME_OVER') {
        $script:UI['TxtReasonTag'].Text = '🏁 对局已结束'
        $script:UI['BadgeReason'].Background = Get-Brush '#3B1F0B'; $script:UI['BadgeReason'].BorderBrush = Get-Brush '#F59E0B'
        $script:UI['TxtAiHeadline'].Text = '本局已结束 · 自动待机中'
        $script:UI['TxtAiHeadline'].Foreground = Get-Brush '#FDE68A'
        $script:UI['TxtAiSubline'].Text = "$($script:State.GameOverReason) · 下一局发牌时自动重开，无需手动点新局"
        $script:UI['TxtSeatCounts'].Text = "左$($script:State.LeftCardCount) · 右$($script:State.RightCardCount) · 我$myShown"
        $script:UI['MiniSummaryText'].Text = '已结束 · 自动待机'
    } elseif ($script:State.GamePhase -eq 'PLAYING' -and (-not $script:State.HasNoPlayBanner) -and ($script:State.ActiveTurnSeat -eq 1 -or $script:State.ActiveTurnSeat -eq 2)) {
        $who = if ($script:State.ActiveTurnSeat -eq 2) { '左家' } else { '右家' }
        $script:UI['TxtReasonTag'].Text = "⏳ 等待$who"
        $script:UI['BadgeReason'].Background = Get-Brush '#1E293B'; $script:UI['BadgeReason'].BorderBrush = Get-Brush '#64748B'
        $script:UI['TxtAiHeadline'].Text = "倒计时指向${who} · 等待出牌"
        $script:UI['TxtAiHeadline'].Foreground = Get-Brush '#94A3B8'
        $script:UI['TxtAiSubline'].Text = '出牌后将自动记录日志并实时重算胜率与最优解'
        $script:UI['TxtSeatCounts'].Text = "左$($script:State.LeftCardCount) · 右$($script:State.RightCardCount) · 我$myShown"
        $script:UI['MiniSummaryText'].Text = "等待$who"
    } elseif ($null -ne $adv) {
        if ($adv.Mode -eq 'WAIT') {
            $script:UI['TxtReasonTag'].Text = $adv.ReasonTag
            $script:UI['BadgeReason'].Background = Get-Brush '#3B1F0B'; $script:UI['BadgeReason'].BorderBrush = Get-Brush '#F59E0B'
            $script:UI['TxtAiHeadline'].Text = $adv.Headline
            $script:UI['TxtAiHeadline'].Foreground = Get-Brush '#FBBF24'
            $script:UI['TxtAiSubline'].Text = $adv.Subline
            $script:UI['TxtSeatCounts'].Text = "左$($script:State.LeftCardCount) · 右$($script:State.RightCardCount) · 我$myShown"
        } else {
            $wr = [double]$adv.WinRatePct
            $script:UI['TxtWinRate'].Text = ("{0:F1}%" -f $wr)
            $winColor = if ($wr -ge 58.0) { '#34D399' } elseif ($wr -ge 40.0) { '#FBBF24' } else { '#F87171' }
            $script:UI['TxtWinRate'].Foreground = Get-Brush $winColor
            $script:UI['BarWinFill'].Background = Get-Brush $winColor
            $script:UI['ColWin'].Width = New-Object System.Windows.GridLength([Math]::Max(1.0, $wr), [System.Windows.GridUnitType]::Star)
            $script:UI['ColLose'].Width = New-Object System.Windows.GridLength([Math]::Max(1.0, 100.0 - $wr), [System.Windows.GridUnitType]::Star)

            $script:UI['TxtSeatCounts'].Text = "左$($script:State.LeftCardCount) · 右$($script:State.RightCardCount) · 我$myShown · 约$($adv.EstimatedTurns)手"
            $script:UI['TxtReasonTag'].Text = $adv.ReasonTag
            $script:UI['TxtAiHeadline'].Text = $adv.Headline
            $script:UI['TxtAiSubline'].Text = $adv.Subline

            if ($wr -le 0.0 -or $adv.ReasonTag -match '必败') {
                $script:UI['TxtAiHeadline'].Foreground = Get-Brush '#F87171'
                $script:UI['BadgeReason'].Background = Get-Brush '#450A0A'; $script:UI['BadgeReason'].BorderBrush = Get-Brush '#EF4444'
            } elseif ($wr -ge 100.0 -or $adv.Headline -match '必胜|强烈建议夺权|建议夺权' -or $adv.ReasonTag -match '必胜') {
                $script:UI['TxtAiHeadline'].Foreground = Get-Brush '#4ADE80'
                $script:UI['BadgeReason'].Background = Get-Brush '#064E3B'; $script:UI['BadgeReason'].BorderBrush = Get-Brush '#10B981'
            } elseif ($adv.Headline -match '放弃|PASS') {
                $script:UI['TxtAiHeadline'].Foreground = Get-Brush '#93C5FD'
                $script:UI['BadgeReason'].Background = Get-Brush '#1E293B'; $script:UI['BadgeReason'].BorderBrush = Get-Brush '#64748B'
            } else {
                $script:UI['TxtAiHeadline'].Foreground = Get-Brush '#FDE047'
                $script:UI['BadgeReason'].Background = Get-Brush '#1E3A5F'; $script:UI['BadgeReason'].BorderBrush = Get-Brush '#38BDF8'
            }

            $shortHead = $adv.Headline -replace '推荐出：', '出:' -replace '推荐：', ''
            $script:UI['MiniSummaryText'].Text = ("{0:F0}% | {1}" -f $wr, $shortHead)
        }
    } else {
        $script:UI['TxtWinRate'].Text = '--%'
        $script:UI['TxtWinRate'].Foreground = Get-Brush '#64748B'
        $script:UI['TxtSeatCounts'].Text = "左$($script:State.LeftCardCount) · 右$($script:State.RightCardCount) · 我$myShown"
        $script:UI['TxtReasonTag'].Text = '🤖 待机等待开局'
        $script:UI['BadgeReason'].Background = Get-Brush '#1E3A5F'; $script:UI['BadgeReason'].BorderBrush = Get-Brush '#38BDF8'
        $script:UI['TxtAiHeadline'].Text = '等待发牌或翻底牌，全自动识别并求解'
        $script:UI['TxtAiHeadline'].Foreground = Get-Brush '#FDE047'
        $script:UI['TxtAiSubline'].Text = '顺时针：我 → 左家 → 右家 → 我 · 终局自动待机 · 下局自动重置'
        $script:UI['MiniSummaryText'].Text = "外牌$($info.TotalRemaining)"
    }

    # 15-Column Outer Card Strip
    foreach ($r in $script:Ranks) {
        $c = [int]$script:State.Remaining[$r]
        $bd = $script:CardBorders[$r]
        $rkLbl = $script:CardRankLabels[$r]
        $cntLbl = $script:CardCountLabels[$r]
        $cntLbl.Text = [string]$c

        if ($c -eq 0) {
            $bd.Background = Get-Brush '#111827'; $bd.BorderBrush = Get-Brush '#1F2937'
            $rkLbl.Foreground = Get-Brush '#475569'; $cntLbl.Foreground = Get-Brush '#334155'
        } elseif ($r -eq '大' -or $r -eq '小') {
            if ($info.RocketRisk) {
                $bd.Background = Get-Brush '#3F1219'; $bd.BorderBrush = Get-Brush '#EF4444'
                $rkLbl.Foreground = if ($r -eq '大') { Get-Brush '#FCA5A5' } else { Get-Brush '#E2E8F0' }
                $cntLbl.Foreground = Get-Brush '#F87171'
            } else {
                $bd.Background = Get-Brush '#2E1E3B'; $bd.BorderBrush = Get-Brush '#A855F7'
                $rkLbl.Foreground = if ($r -eq '大') { Get-Brush '#FDE68A' } else { Get-Brush '#E2E8F0' }
                $cntLbl.Foreground = Get-Brush '#D8B4FE'
            }
        } elseif ($c -eq 4) {
            $bd.Background = Get-Brush '#361B12'; $bd.BorderBrush = Get-Brush '#F59E0B'
            $rkLbl.Foreground = Get-Brush '#FEF3C7'; $cntLbl.Foreground = Get-Brush '#FBBF24'
        } elseif ($r -eq '2' -or $r -eq 'A' -or $r -eq 'K') {
            $bd.Background = Get-Brush '#162A45'; $bd.BorderBrush = Get-Brush '#38BDF8'
            $rkLbl.Foreground = Get-Brush '#E0F2FE'; $cntLbl.Foreground = Get-Brush '#7DD3FC'
        } else {
            $bd.Background = Get-Brush '#1B2538'; $bd.BorderBrush = Get-Brush '#334155'
            $rkLbl.Foreground = Get-Brush '#CBD5E1'; $cntLbl.Foreground = Get-Brush '#F1F5F9'
        }
    }

    $bombTxt = if ($info.BombCount -gt 0) { "潜在炸弹($($info.BombCount))：$($info.PossibleBombs -join ' ')" } else { '潜在炸弹：无' }
    $missTxt = if ($info.MissingRanks.Count -gt 0) { " · 断张：$($info.MissingRanks -join ' ')" } else { '' }
    $script:UI['TxtBombAlert'].Text = "$bombTxt$missTxt"
    $script:UI['TxtBombAlert'].Foreground = if ($info.BombCount -gt 0) { Get-Brush '#FBBF24' } else { Get-Brush '#34D399' }

    Render-BottomChips
}

# ============================================================
# Wire Native WindowChrome Scaling, Hardware Opacity & Background Vision Worker
# ============================================================
$script:OverlayHwnd = [IntPtr]::Zero
$script:DesignWidth = 610.0
$script:ResizeHook = New-Object OverlayResizeHook

function Get-WindowDpiScale {
    try {
        $ps = [System.Windows.PresentationSource]::FromVisual($script:Window)
        if ($null -ne $ps -and $null -ne $ps.CompositionTarget) {
            return [double]$ps.CompositionTarget.TransformToDevice.M11
        }
    } catch {}
    return 1.0
}

function Sync-WindowAspectHeight {
    param([double]$TargetWidth = 0)
    $rootCard = $script:UI['RootCard']
    # Invalidate full ancestor chain from LogListBox -> MainBody -> StackPanel -> RootCard so Measure never uses stale cache
    $cur = $script:UI['LogListBox']
    while ($null -ne $cur) {
        if ($cur -is [System.Windows.UIElement]) { $cur.InvalidateMeasure() }
        if ($cur -eq $rootCard) { break }
        $cur = $cur.Parent
    }
    $rootCard.Measure((New-Object System.Windows.Size($script:DesignWidth, [double]::PositiveInfinity)))
    $designH = [Math]::Max(28.0, [Math]::Ceiling($rootCard.DesiredSize.Height))
    $ratio = $script:DesignWidth / $designH
    $script:ResizeHook.AspectRatio = $ratio

    $dpi = Get-WindowDpiScale
    $script:ResizeHook.MinPxWidth = [int][Math]::Round(380.0 * $dpi)
    $script:ResizeHook.MaxPxWidth = [int][Math]::Round(1400.0 * $dpi)

    $w = if ($TargetWidth -ge 380.0) { $TargetWidth }
         elseif ($script:Window.Width -ge 380.0) { [double]$script:Window.Width }
         else { [double]$script:State.WindowWidth }
    $w = [Math]::Max(380.0, [Math]::Min(1400.0, $w))
    $script:State.WindowWidth = [Math]::Round($w)
    $script:Window.Width = [Math]::Round($w)
    $script:Window.Height = [Math]::Max(22.0, [Math]::Round($w / $ratio))
}

function Sync-VisionWorkerConfig {
    if ($TestOnly) { return }
    $paused = [bool]($script:State.GameMinimized -or $script:ResizeHook.IsSizingOrMoving)
    $maskRect = [System.Drawing.Rectangle]::Empty
    if ((-not $script:State.AntiCapture) -and $script:OverlayHwnd -ne [IntPtr]::Zero) {
        $maskRect = [NativeOverlayHelper]::GetWindowScreenRect($script:OverlayHwnd)
        if ((-not $script:State.OverlayOverlapWarned) -and (-not $maskRect.IsEmpty) -and (-not $script:State.CaptureRect.IsEmpty)) {
            $cr = $script:State.CaptureRect
            $botZone = New-Object System.Drawing.Rectangle(
                ($cr.X + [int]($cr.Width * 0.42)), ($cr.Y + [int]($cr.Height * 0.01)),
                [int]($cr.Width * 0.21), [int]($cr.Height * 0.20)
            )
            $playZone = New-Object System.Drawing.Rectangle(
                ($cr.X + [int]($cr.Width * 0.22)), ($cr.Y + [int]($cr.Height * 0.28)),
                [int]($cr.Width * 0.56), [int]($cr.Height * 0.26)
            )
            if ($maskRect.IntersectsWith($playZone)) {
                $script:State.OverlayOverlapWarned = $true
                Add-PlayLog -Text '⚠ 防录屏已关且窗口盖住出牌区（请收起日志、移开窗口或开启防录屏，避免遮挡对手出牌）' -AccentHex '#FBBF24'
            } elseif ($maskRect.IntersectsWith($botZone)) {
                $script:State.OverlayOverlapWarned = $true
                Add-PlayLog -Text '⚠ 防录屏已关且窗口盖住底牌区（仍可出牌求解；移开或开防录屏可读底牌）' -AccentHex '#FBBF24'
            }
        }
    }
    $interval = if ($script:State.GamePhase -eq 'GAME_OVER') { 260 } else { 85 }
    $script:VisionWorker.Configure($script:State.CaptureRect, $maskRect, $true, $paused, $interval)
}

$script:ResizeHook.add_EnterSizeMove({
    Sync-VisionWorkerConfig
})
$script:ResizeHook.add_ExitSizeMove({
    if ($script:Window.Width -ge 380.0) {
        $script:State.WindowWidth = [Math]::Round([double]$script:Window.Width)
        Save-AppConfig
    }
    $script:VisionWorker.RequestCacheReset()
    $script:State.OverlayOverlapWarned = $false
    Sync-VisionWorkerConfig
})

$script:Window.Add_SourceInitialized({
    $interop = New-Object System.Windows.Interop.WindowInteropHelper($script:Window)
    $script:OverlayHwnd = $interop.Handle
    $script:ResizeHook.Attach($script:OverlayHwnd)
    [NativeOverlayHelper]::EnableNativeRoundedCorners($script:OverlayHwnd)
    [void][NativeOverlayHelper]::SetWindowAlpha($script:OverlayHwnd, [double]$script:State.OpacityVal)
    [void][NativeOverlayHelper]::SetAntiCapture($script:OverlayHwnd, [bool]$script:State.AntiCapture)
    Sync-WindowAspectHeight -TargetWidth ([double]$script:State.WindowWidth)
    Sync-VisionWorkerConfig
})

$script:UI['ChkAntiCapture'].Add_Click({
    $enabled = [bool]$script:UI['ChkAntiCapture'].IsChecked
    $script:State.AntiCapture = $enabled
    if ($script:OverlayHwnd -ne [IntPtr]::Zero) {
        [void][NativeOverlayHelper]::SetAntiCapture($script:OverlayHwnd, $enabled)
    }
    $script:State.OverlayOverlapWarned = $false
    $script:VisionWorker.RequestCacheReset()
    Sync-VisionWorkerConfig
    Save-AppConfig
    if ($enabled) {
        Add-PlayLog -Text '🔒 已开启防录屏截屏（截图/录屏隐藏，可任意叠放不挡识别）' -AccentHex '#38BDF8'
    } else {
        Add-PlayLog -Text '🔓 已关闭防录屏截屏（截图/录屏可见；请勿盖住游戏底牌与出牌区）' -AccentHex '#FBBF24'
    }
})

$script:UI['HeaderBar'].Add_MouseLeftButtonDown({
    param($sender, $e)
    if ($e.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
        try { $script:Window.DragMove() } catch {}
    }
})

$script:UI['BtnClose'].Add_Click({ Save-AppConfig; $script:Window.Close() })
$script:UI['BtnNewGame'].Add_Click({ Reset-MatchState -ReasonLog '🔄 已手动重置新一局，等待发牌'; Update-UI; Sync-VisionWorkerConfig })

$script:UI['BtnCollapse'].Add_Click({
    $script:State.IsCollapsed = -not $script:State.IsCollapsed
    if ($script:State.IsCollapsed) {
        $script:UI['MainBody'].Visibility = [System.Windows.Visibility]::Collapsed
        $script:UI['MiniSummaryText'].Visibility = [System.Windows.Visibility]::Visible
        $script:UI['TitleText'].Text = '环带'
        $script:UI['BtnCollapse'].Content = '展开'
        $script:UI['HeaderBar'].BorderThickness = New-Object System.Windows.Thickness(0)
    } else {
        $script:UI['MainBody'].Visibility = [System.Windows.Visibility]::Visible
        $script:UI['MiniSummaryText'].Visibility = [System.Windows.Visibility]::Collapsed
        $script:UI['TitleText'].Text = '环带斗牌求解器'
        $script:UI['BtnCollapse'].Content = '收起'
        $script:UI['HeaderBar'].BorderThickness = New-Object System.Windows.Thickness(0, 0, 0, 1)
    }
    Sync-WindowAspectHeight -TargetWidth ([double]$script:State.WindowWidth)
    Sync-VisionWorkerConfig
})

$script:UI['BtnExpandLog'].Add_Click({
    $script:State.IsLogExpanded = -not $script:State.IsLogExpanded
    $script:UI['LogListBox'].Height = if ($script:State.IsLogExpanded) { 126 } else { 42 }
    $script:UI['BtnExpandLog'].Content = if ($script:State.IsLogExpanded) { '收起' } else { '展开' }
    $script:State.OverlayOverlapWarned = $false
    Sync-WindowAspectHeight -TargetWidth ([double]$script:State.WindowWidth)
    Sync-VisionWorkerConfig
    if ($script:LogEntries.Count -gt 0) {
        $script:UI['LogListBox'].ScrollIntoView($script:LogEntries[$script:LogEntries.Count - 1])
    }
})

$script:UI['BtnExportLog'].Add_Click({
    try {
        $exported = Export-DiagnosticReport
        Add-PlayLog -Text "📋 已导出脱敏诊断报告到桌面（可直接拖进 GitHub Issue 反馈）" -AccentHex '#38BDF8'
        try { Start-Process 'explorer.exe' -ArgumentList "/select,`"$exported`"" } catch {}
    } catch {
        Write-DiagLog -Level 'ERR' -Message "Export-DiagnosticReport failed: $($_.Exception.Message)"
        Add-PlayLog -Text "⚠ 导出诊断报告失败：$($_.Exception.Message)" -AccentHex '#F87171'
    }
})

$script:Window.Dispatcher.add_UnhandledException({
    param($sender, $e)
    try {
        $exMsg = ConvertTo-SanitizedDiagText -Text ($e.Exception.ToString())
        Write-DiagLog -Level 'CRASH' -Message $exMsg
        if (-not (Test-Path $script:LogDir)) { [void](New-Item -ItemType Directory -Path $script:LogDir -Force) }
        $crashFile = Join-Path $script:LogDir 'crash.log'
        [System.IO.File]::AppendAllText($crashFile, "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [UI_DISPATCHER]`r`n$exMsg`r`n", [System.Text.UTF8Encoding]::new($false))
    } catch {}
})

$script:UI['SliderOpacity'].Add_ValueChanged({
    param($sender, $e)
    if ($null -ne $script:Window) {
        $val = [Math]::Round($e.NewValue, 2)
        $script:State.OpacityVal = $val
        if ($script:OverlayHwnd -ne [IntPtr]::Zero) {
            [void][NativeOverlayHelper]::SetWindowAlpha($script:OverlayHwnd, $val)
        }
        $script:UI['TxtOpacityPct'].Text = "$([int][Math]::Round($val * 100))%"
    }
})

# Lightweight 35ms UI-thread consumer (<0.01ms when idle; heavy scan runs on AsyncVisionWorker!)
$script:ScanBusy = $false
$script:ScanTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:ScanTimer.Interval = [TimeSpan]::FromMilliseconds(35)
$script:ScanTimer.Add_Tick({
    if ($script:ScanBusy -or $script:ResizeHook.IsSizingOrMoving) { return }
    $script:ScanBusy = $true
    try {
        $script:State.WinProbeTick++
        if ($script:State.WinProbeTick -eq 1 -or ($script:State.WinProbeTick % 42) -eq 0) {
            Update-GameWindowTarget
            Sync-VisionWorkerConfig
        }
        if ($script:State.GameMinimized) { return }

        $workerErr = $null
        $res = $script:VisionWorker.TryTakeResult([ref]$workerErr)
        if (-not [string]::IsNullOrEmpty($workerErr)) {
            if ($workerErr -ne $script:State.LastWorkerErrMsg) {
                $script:State.LastWorkerErrMsg = $workerErr
                Write-DiagLog -Level 'ERR' -Message "VisionWorker error: $workerErr"
            }
        } elseif ($null -ne $res) {
            $script:State.LastWorkerErrMsg = ''
        }
        if ($null -ne $res) {
            $prevPhase = $script:State.GamePhase
            $changed = Process-ScanResult -ScanRes $res
            if ($changed) { Update-UI }
            if ($script:State.GamePhase -ne $prevPhase) { Sync-VisionWorkerConfig }
        }
    } catch {
        Write-DiagLog -Level 'ERR' -Message "ScanTick exception: $($_.Exception.Message) @ line $($_.InvocationInfo.ScriptLineNumber)"
    } finally {
        $script:ScanBusy = $false
    }
})

# ============================================================
# Startup & Comprehensive 10-Suite Automated Regression Tests
# ============================================================
Initialize-CardStrip

if ($ProbeLiveScreen) {
    Update-GameWindowTarget
    $res = $script:Vision.CaptureAndScan($script:State.CaptureRect, $false)
    Write-Output "LIVE_PROBE_V6_OK Target='$($script:State.TargetLabel)' Min=$($script:State.GameMinimized) ScanMs=$($res.ElapsedMs) Turn=$($res.ActiveTurnSeat) NoPlay=$($res.HasNoPlayBanner) LL=$($res.DetectedLandlordSeat) StartBid=$($res.StartBidderSeat) BidAct=($($res.LeftBidAction),$($res.RightBidAction)) PassBub=($($res.LeftPassBubble),$($res.RightPassBubble)) Hud=($($res.DetectedLeftCount),$($res.DetectedRightCount),$($res.DetectedMyCount))"
    exit 0
}

if ($TestOnly) {
    if (-not $script:DouZero.IsLoaded) { throw "DouZero models failed to load: $($script:DouZero.LoadError)" }

    # Helper to synthesize TableScanResult for full state-machine simulation
    function New-FakeScan {
        param(
            [string[]]$Bottom = @(), [string[]]$Hand = @(), [string[]]$Left = @(),
            [string[]]$Right = @(), [string[]]$MyPlay = @(),
            [int]$LL = -1, [int]$HudL = -1, [int]$HudR = -1, [int]$HudM = -1,
            [int]$Turn = -1, [bool]$NoPlay = $false, [bool]$HasBadge = $true, [bool]$Bid = $false,
            [int]$StartBid = -1, [int]$LeftBid = 0, [int]$RightBid = 0,
            [bool]$LeftPassBub = $false, [bool]$RightPassBub = $false
        )
        $sr = New-Object HuandaiVisionEngine+TableScanResult
        foreach ($r in $Bottom) { $sr.Bottom3.Add((New-Object HuandaiVisionEngine+CardMatch -Property @{ Rank=$r; Score=0.95 })) }
        foreach ($r in $Hand)   { $sr.MyHand.Add((New-Object HuandaiVisionEngine+CardMatch -Property @{ Rank=$r; Score=0.95 })) }
        foreach ($r in $Left)   { $sr.LeftPlayed.Add((New-Object HuandaiVisionEngine+CardMatch -Property @{ Rank=$r; Score=0.95 })) }
        foreach ($r in $Right)  { $sr.RightPlayed.Add((New-Object HuandaiVisionEngine+CardMatch -Property @{ Rank=$r; Score=0.95 })) }
        foreach ($r in $MyPlay) { $sr.MyPlayed.Add((New-Object HuandaiVisionEngine+CardMatch -Property @{ Rank=$r; Score=0.95 })) }
        $sr.DetectedLandlordSeat = $LL; $sr.DetectedLeftCount = $HudL; $sr.DetectedRightCount = $HudR; $sr.DetectedMyCount = $HudM
        $sr.ActiveTurnSeat = $Turn; $sr.HasNoPlayBanner = $NoPlay; $sr.HasAnyRoleBadge = $HasBadge; $sr.IsBiddingButtonVisible = $Bid
        $sr.StartBidderSeat = $StartBid; $sr.LeftBidAction = $LeftBid; $sr.RightBidAction = $RightBid
        $sr.LeftPassBubble = $LeftPassBub; $sr.RightPassBubble = $RightPassBub
        return $sr
    }

    # TEST 1: Clockwise roles & turn order
    if ([DouDizhuAI]::NextSeat(0) -ne 2 -or [DouDizhuAI]::NextSeat(2) -ne 1 -or [DouDizhuAI]::NextSeat(1) -ne 0) { throw "NextSeat failed" }
    if ([DouZeroEngine]::GetMyRole(0) -ne [DzRole]::Landlord -or [DouZeroEngine]::GetMyRole(1) -ne [DzRole]::LandlordDown -or [DouZeroEngine]::GetMyRole(2) -ne [DzRole]::LandlordUp) { throw "GetMyRole failed" }
    Write-Output "TEST_1_CLOCKWISE_ROLES: PASS"

    # TEST 2: Image 1 (1-card Left Landlord played A A, Right passed -> PASS MUST be 0.0% forced loss)
    Reset-MatchState
    Set-BottomCardsAuto -CardRanks @('K','4','10')
    Set-LandlordSeatInternal -Seat 2 -Force $true
    $script:State.LiveMyHand = @('K','K','10','8','7','6','6','4','4','3','3'); $script:State.LiveMyCount = 11
    $script:State.HandLocked = $true; $script:State.ActiveTurnSeat = 0
    $script:State.LeftCardCount = 1; $script:State.HudLeftLocked = $true
    $script:State.RightCardCount = 1; $script:State.HudRightLocked = $true
    [void](Update-OpponentPlayZone -ActorSeat 2 -NewRanks @('A','A'))
    [void](Update-OpponentPlayZone -ActorSeat 2 -NewRanks @('A')) # flicker must not downgrade A A!
    if ($script:State.LiveLeftRanks.Count -ne 2) { throw "Flicker protection failed" }
    [void](Refresh-AISolver -Force $true); Update-UI
    if ($script:State.LastAdvice.WinRatePct -ne 0.0 -or $script:UI['TxtAiHeadline'].Text -notmatch 'PASS') {
        throw "TEST_2 failed: $($script:UI['TxtWinRate'].Text) | $($script:UI['TxtAiHeadline'].Text)"
    }
    Write-Output "TEST_2_FORCED_LOSS_0PCT: PASS | $($script:UI['TxtWinRate'].Text) | $($script:UI['TxtReasonTag'].Text) | $($script:UI['TxtAiSubline'].Text)"

    # TEST 3: Image 2 (Left J + Right A -> clockwise target MUST be Right[A], zero illegal K/A)
    Reset-MatchState
    Set-BottomCardsAuto -CardRanks @('K','4','10')
    Set-LandlordSeatInternal -Seat 2 -Force $true
    $script:State.LiveMyHand = @('A','K','K','Q','10','8','7','6','6','5','5','5','5','4','4','3','3')
    $script:State.HandLocked = $true; $script:State.ActiveTurnSeat = 0
    $script:State.LeftCardCount = 8; $script:State.HudLeftLocked = $true
    $script:State.RightCardCount = 3; $script:State.HudRightLocked = $true
    [void](Update-OpponentPlayZone -ActorSeat 2 -NewRanks @('J'))
    [void](Update-OpponentPlayZone -ActorSeat 1 -NewRanks @('A'))
    [void](Refresh-AISolver -Force $true); Update-UI
    if ($script:UI['TxtAiSubline'].Text -notmatch '压 右家\[A\]') { throw "TEST_3 wrong target: $($script:UI['TxtAiSubline'].Text)" }
    foreach ($mv in $script:State.LastAdvice.TopMoves) {
        if (-not $mv.IsPass -and $mv.ActionText -ne '5 5 5 5') { throw "TEST_3 illegal move: $($mv.ActionText)" }
    }
    Write-Output "TEST_3_CLOCKWISE_RIGHT_BEATS_LEFT: PASS | $($script:UI['TxtAiHeadline'].Text) | $($script:UI['TxtAiSubline'].Text)"

    # TEST 4: NEW IMAGE 1 REGRESSION — Partial table play [K Q J 10] (missing A) MUST NEVER degrade to Free Lead!
    Reset-MatchState
    Set-BottomCardsAuto -CardRanks @('A','Q','6')
    Set-LandlordSeatInternal -Seat 2 -Force $true
    $script:State.LiveMyHand = @('SML','2','2','A','Q','J','10','8','7','7','5','5','4','4','4','3','3')
    $script:State.HandLocked = $true; $script:State.ActiveTurnSeat = 0
    $script:State.LeftCardCount = 15; $script:State.RightCardCount = 17
    [void](Update-OpponentPlayZone -ActorSeat 2 -NewRanks @('K','Q','J','10'))
    # Case 4a: Without NoPlay banner -> MUST return Mode=WAIT, NOT Free Lead!
    $script:State.HasNoPlayBanner = $false
    [void](Refresh-AISolver -Force $true); Update-UI
    if ($script:State.LastAdvice.Mode -ne 'WAIT') { throw "TEST_4a failed: partial play degraded to $($script:State.LastAdvice.Mode) ($($script:State.LastAdvice.Headline))" }
    # Case 4b: With "无牌可出" banner visible -> MUST lock PASS, NEVER recommend A!
    $script:State.HasNoPlayBanner = $true
    [void](Refresh-AISolver -Force $true); Update-UI
    if ($script:UI['TxtAiHeadline'].Text -notmatch 'PASS') { throw "TEST_4b NoPlay banner failed: $($script:UI['TxtAiHeadline'].Text)" }
    Write-Output "TEST_4_PARTIAL_PLAY_AND_NOPLAY_GUARD: PASS (WAIT without banner; strict PASS with NoPlay banner)"

    # TEST 5: NEW IMAGE 2 REGRESSION — Auto New-Game on Bottom3 change (A Q 6 -> 8 J 7) + Auto Landlord Switch (Left -> Right) + Turn Timer PASS log
    $sNew = New-FakeScan -Bottom @('8','J','7') -Hand @('SML','2','A','A','A','K','Q','Q','8','8','6','5','5','3','3','3','4') `
        -LL 1 -HudL 17 -HudR 20 -HudM 17 -Turn 1
    [void](Process-ScanResult -ScanRes $sNew)
    [void](Process-ScanResult -ScanRes $sNew) # 2nd stable frame triggers auto new-game!
    if ($script:State.LandlordSeat -ne 1 -or $script:State.BottomSigLocked -ne '7,8,J') {
        throw "TEST_5 auto new-game/landlord switch failed: LL=$($script:State.LandlordSeat) Bot=$($script:State.BottomSigLocked)"
    }
    # Simulate turn timer moving Right(1) -> Me(0) without Right playing -> logs Right PASS!
    $sTurnR = New-FakeScan -Bottom @('8','J','7') -Hand @('SML','2','A','A','A','K','Q','Q','8','8','6','5','5','3','3','3','4') -LL 1 -HudL 4 -HudR 2 -HudM 16 -Turn 1
    [void](Process-ScanResult -ScanRes $sTurnR); [void](Process-ScanResult -ScanRes $sTurnR)
    $sTurnM = New-FakeScan -Bottom @('8','J','7') -Hand @('SML','2','A','A','A','K','Q','Q','8','8','6','5','5','3','3','3','4') -LL 1 -HudL 4 -HudR 2 -HudM 16 -Turn 0 -Left @('K','K')
    [void](Process-ScanResult -ScanRes $sTurnM); [void](Process-ScanResult -ScanRes $sTurnM)
    $hasRightPassLog = @($script:LogEntries | Where-Object { $_.Message -match '右家放弃' }).Count -gt 0
    if (-not $hasRightPassLog) { throw "TEST_5 expected automatic Right PASS log on turn-arrow transition!" }
    Write-Output "TEST_5_AUTO_NEWGAME_AND_TURN_LOG: PASS (Auto reset A Q 6->8 J 7, LL switched to Right, $($script:LogEntries.Count) log lines)"

    # TEST 6: Auto Game-Over when opponent hits 0 cards OR settlement screen (brief 4-frame cutscene must NOT trigger, 18 empty frames MUST!) -> Auto wake-up on next game!
    $sEnd = New-FakeScan -Bottom @() -Hand @() -LL -1 -HudL -1 -HudR -1 -HudM -1 -Turn -1 -HasBadge $false
    for ($k = 0; $k -lt 4; $k++) { [void](Process-ScanResult -ScanRes $sEnd) }
    if ($script:State.GamePhase -eq 'GAME_OVER') { throw "TEST_6 brief 4-frame cutscene falsely triggered GAME_OVER!" }
    for ($k = 0; $k -lt 15; $k++) { [void](Process-ScanResult -ScanRes $sEnd) }
    if ($script:State.GamePhase -ne 'GAME_OVER') { throw "TEST_6 auto game-over failed after 18 empty frames: phase=$($script:State.GamePhase)" }
    Update-UI
    if ($script:UI['TxtTurn'].Text -ne '已结束') { throw "TEST_6 UI game-over badge failed: $($script:UI['TxtTurn'].Text)" }
    # Wake up automatically on next bidding screen
    $sWake = New-FakeScan -Hand @('BIG','2','2','A','K','K','Q','J','J','8','7','7','7','6','5','4','4') -Turn 0 -HasBadge $false -Bid $true
    [void](Process-ScanResult -ScanRes $sWake); [void](Process-ScanResult -ScanRes $sWake)
    if ($script:State.GamePhase -ne 'BIDDING') { throw "TEST_6 auto wake-up from GAME_OVER failed: phase=$($script:State.GamePhase)" }
    Write-Output "TEST_6_AUTO_GAMEOVER_AND_WAKEUP: PASS (Idle on settlement -> auto wake into BIDDING)"

    # TEST 7: Teammate 1-card forced win (100.0%)
    Reset-MatchState
    Set-BottomCardsAuto -CardRanks @('3','4','5')
    Set-LandlordSeatInternal -Seat 1 -Force $true
    $script:State.LiveMyHand = @('2','2','9','8','7'); $script:State.HandLocked = $true; $script:State.ActiveTurnSeat = 0
    $script:State.LeftCardCount = 1; $script:State.RightCardCount = 10
    [void](Update-OpponentPlayZone -ActorSeat 2 -NewRanks @('Q','Q'))
    [void](Refresh-AISolver -Force $true); Update-UI
    if (-not $script:State.LastAdvice.TopMoves[0].IsPass -or $script:State.LastAdvice.WinRatePct -ne 100.0) { throw "TEST_7 failed" }
    Write-Output "TEST_7_TEAMMATE_1CARD_100PCT: PASS"

    # TEST 8: Randomized 50-scenario strict legality fuzz test
    $rng = New-Object System.Random(20261224)
    $full = New-Object System.Collections.Generic.List[int]
    for ($r = 0; $r -le 12; $r++) { for ($k = 0; $k -lt 4; $k++) { $full.Add($r) } }
    $full.Add(13); $full.Add(14)
    for ($iter = 0; $iter -lt 50; $iter++) {
        $deck = New-Object 'System.Collections.Generic.List[int]' (,$full)
        for ($i = $deck.Count - 1; $i -gt 0; $i--) { $j = $rng.Next($i + 1); $tmp = $deck[$i]; $deck[$i] = $deck[$j]; $deck[$j] = $tmp }
        $myN = $rng.Next(2, 18); $lN = $rng.Next(1, 16); $rN = $rng.Next(1, 16)
        $myH = New-Object int[] 15; $pool = New-Object int[] 15
        for ($i = 0; $i -lt $myN; $i++) { $myH[$deck[$i]]++ }
        for ($i = $myN; $i -lt [Math]::Min(54, $myN + $lN + $rN); $i++) { $pool[$deck[$i]]++ }
        $llSeat = $iter % 3; $leadSeat = ($iter + 1) % 3
        $tbl = $null; $prevM = [DdzMove]::CreatePass()
        if ($leadSeat -ne 0) {
            $tRank = $rng.Next(0, 13); $tbl = New-Object int[] 15
            if (($iter % 4) -eq 0) { $tbl[$tRank] = 2 } else { $tbl[$tRank] = 1 }
            $prevM = [DouDizhuAI]::ParsePlayedCards($tbl)
        }
        $adv = $script:DouZero.SolveTurnNeural($myH, $pool, (New-Object int[] 15), $llSeat, $leadSeat, $tbl, $rN, $lN, (New-Object int[] 15), (New-Object int[] 15), (New-Object int[] 15), (New-Object int[] 15), (New-Object 'System.Collections.Generic.List[int[]]'), 0, $false)
        foreach ($tm in $adv.TopMoves) {
            if ($tm.IsPass) { if ($leadSeat -eq 0) { throw "Fuzz[$iter] PASS on lead" } }
            else {
                $rkArr = if ($tm.ActionText -match '王炸') { @('大','小') } else { $tm.ActionText -split ' ' }
                $mm = [DouDizhuAI]::ParsePlayedCards([DouDizhuAI]::RanksToCounts([string[]]$rkArr))
                if (-not $mm.IsValid -or (-not [DouDizhuAI]::HandContainsMove($myH, $mm)) -or ($leadSeat -ne 0 -and (-not $mm.Beats($prevM)))) {
                    throw "Fuzz[$iter] illegal move $($tm.ActionText)"
                }
            }
        }
    }
    Write-Output "TEST_8_FUZZ_50_LEGALITY: PASS (0 illegal moves)"

    # TEST 9: Real Lossless Game Screenshots Regression (set env HUANDAI_TEST_SHOTS or place PNGs in .\test-shots)
    $shotDir = if (-not [string]::IsNullOrWhiteSpace($env:HUANDAI_TEST_SHOTS)) { $env:HUANDAI_TEST_SHOTS } else { Join-Path $script:ProjectRoot 'test-shots' }
    if (Test-Path $shotDir) {
        $expectedShots = @(
            @{ File='屏幕截图 2026-12-23 160903.png'; Turn=0;  NoPlay=$false; Badge=$true;  LL=0;  L=17; R=17; M=20; Hand=20; LCnt=0; RCnt=0; StartBid=-1; LBid=0; RBid=0; RPass=$false },
            @{ File='屏幕截图 2026-12-24 192430.png'; Turn=0;  NoPlay=$false; Badge=$false; LL=-1; L=-1; R=-1; M=-1; Hand=17; LCnt=0; RCnt=0; StartBid=0;  LBid=0; RBid=0; RPass=$false },
            @{ File='屏幕截图 2026-12-24 192449.png'; Turn=-1; NoPlay=$false; Badge=$true;  LL=0;  L=17; R=17; M=20; Hand=20; LCnt=0; RCnt=0; StartBid=-1; LBid=0; RBid=0; RPass=$false },
            @{ File='屏幕截图 2026-12-24 192550.png'; Turn=2;  NoPlay=$false; Badge=$true;  LL=0;  L=15; R=15; M=17; Hand=17; LCnt=0; RCnt=1; StartBid=-1; LBid=0; RBid=0; RPass=$false },
            @{ File='屏幕截图 2026-12-24 192653.png'; Turn=-1; NoPlay=$false; Badge=$true;  LL=0;  L=12; R=14; M=7;  Hand=7;  LCnt=0; RCnt=0; StartBid=-1; LBid=0; RBid=0; RPass=$false },
            @{ File='屏幕截图 2026-12-24 192800.png'; Turn=0;  NoPlay=$true;  Badge=$true;  LL=0;  L=1;  R=14; M=2;  Hand=2;  LCnt=2; RCnt=0; StartBid=-1; LBid=0; RBid=0; RPass=$true  },
            @{ File='屏幕截图 2026-12-24 192901.png'; Turn=-1; NoPlay=$false; Badge=$false; LL=-1; L=-1; R=-1; M=-1; Hand=0;  LCnt=0; RCnt=0; StartBid=-1; LBid=0; RBid=0; RPass=$false },
            @{ File='屏幕截图 2026-12-24 192912.png'; Turn=0;  NoPlay=$false; Badge=$false; LL=-1; L=-1; R=-1; M=-1; Hand=17; LCnt=0; RCnt=0; StartBid=2;  LBid=1; RBid=2; RPass=$true  }
        )
        foreach ($ex in $expectedShots) {
            $fp = Join-Path $shotDir $ex.File
            if (-not (Test-Path $fp)) { continue }
            $bmp = [System.Drawing.Bitmap]::FromFile($fp)
            try { $sr = $script:Vision.ScanBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $bmp.Width, $bmp.Height))) } finally { $bmp.Dispose() }
            if ($sr.ActiveTurnSeat -ne $ex.Turn -or $sr.HasNoPlayBanner -ne $ex.NoPlay -or
                $sr.HasAnyRoleBadge -ne $ex.Badge -or $sr.DetectedLandlordSeat -ne $ex.LL -or
                $sr.DetectedLeftCount -ne $ex.L -or $sr.DetectedRightCount -ne $ex.R -or $sr.DetectedMyCount -ne $ex.M -or
                $sr.MyHand.Count -ne $ex.Hand -or $sr.LeftPlayed.Count -ne $ex.LCnt -or $sr.RightPlayed.Count -ne $ex.RCnt -or
                $sr.StartBidderSeat -ne $ex.StartBid -or $sr.LeftBidAction -ne $ex.LBid -or $sr.RightBidAction -ne $ex.RBid -or
                $sr.RightPassBubble -ne $ex.RPass) {
                throw "Vision FAILED on $($ex.File): got Turn=$($sr.ActiveTurnSeat) NoPlay=$($sr.HasNoPlayBanner) Badge=$($sr.HasAnyRoleBadge) LL=$($sr.DetectedLandlordSeat) Hud=($($sr.DetectedLeftCount),$($sr.DetectedRightCount),$($sr.DetectedMyCount)) Hand=$($sr.MyHand.Count) L=$($sr.LeftPlayed.Count) R=$($sr.RightPlayed.Count) StartBid=$($sr.StartBidderSeat) BidAct=($($sr.LeftBidAction),$($sr.RightBidAction)) RPass=$($sr.RightPassBubble)"
            }
            Write-Output ("  [VISION OK] {0}: Turn={1,2} NoPlay={2,-5} LL={3,2} Hud=({4,2},{5,2},{6,2}) Hand={7,2} L={8} R={9} Start={10,2} Bid=({11},{12}) RPass={13,-5} ({14}ms)" -f $ex.File, $sr.ActiveTurnSeat, $sr.HasNoPlayBanner, $sr.DetectedLandlordSeat, $sr.DetectedLeftCount, $sr.DetectedRightCount, $sr.DetectedMyCount, $sr.MyHand.Count, $sr.LeftPlayed.Count, $sr.RightPlayed.Count, $sr.StartBidderSeat, $sr.LeftBidAction, $sr.RightBidAction, $sr.RightPassBubble, $sr.ElapsedMs)
        }
        Write-Output "TEST_9_ALL_8_SCREENSHOTS: PASS"
    }

    # TEST 10: USER PHOTO REGRESSION — Me plays J J, Left HUD drops 6->4, vision sees only K -> Dual-Constraint Auto-Repair to K K (对子)!
    Reset-MatchState
    $myHand14 = @('BIG','SML','2','A','10','8','7','6','6','6','5','5','3','3')
    $sInit10 = New-FakeScan -Bottom @('10','Q','K') -Hand ($myHand14 + @('J','J')) -LL 2 -HudL 6 -HudR 12 -HudM 16 -Turn 0
    [void](Process-ScanResult -ScanRes $sInit10); [void](Process-ScanResult -ScanRes $sInit10)
    # Me plays J J
    $sMeJJ = New-FakeScan -Bottom @('10','Q','K') -Hand $myHand14 -MyPlay @('J','J') -LL 2 -HudL 6 -HudR 12 -HudM 14 -Turn 2
    [void](Process-ScanResult -ScanRes $sMeJJ); [void](Process-ScanResult -ScanRes $sMeJJ)
    # Left plays K K (HUD drops 6->4), vision glitches and only returns single K; Right passes; Turn back to Me!
    $sLeftK = New-FakeScan -Bottom @('10','Q','K') -Hand $myHand14 -Left @('K') -LL 2 -HudL 4 -HudR 12 -HudM 14 -Turn 0 -RightPassBub $true
    [void](Process-ScanResult -ScanRes $sLeftK); [void](Process-ScanResult -ScanRes $sLeftK)
    Update-UI
    if ($script:State.LiveLeftRanks.Count -ne 2 -or ($script:State.LiveLeftRanks -join ' ') -ne 'K K') {
        throw "TEST_10a failed: expected repaired Left K K, got [$($script:State.LiveLeftRanks -join ' ')]"
    }
    if ($script:UI['TxtAiSubline'].Text -notmatch '左家\[K K\]') {
        throw "TEST_10a solver did not target Pair K K: $($script:UI['TxtAiHeadline'].Text) | $($script:UI['TxtAiSubline'].Text)"
    }
    foreach ($mv in $script:State.LastAdvice.TopMoves) {
        if (-not $mv.IsPass -and $mv.ActionText -eq 'A') { throw "TEST_10a recommended illegal single A over Pair K K!" }
    }
    $hasRepairLog = @($script:LogEntries | Where-Object { $_.Message -match 'K K \(对子\).*校验补全' }).Count -gt 0
    if (-not $hasRepairLog) { throw "TEST_10a missing repair marker in lyric log!" }

    # TEST 10b: Ambiguous straight refuses guesswork; unique straight (K Q J 10 over K Q J 10 9 -> A K Q J 10) repairs cleanly!
    Reset-MatchState
    $script:State.CurrentTableMove = [DouDizhuAI]::ParsePlayedCards([DouDizhuAI]::RanksToCounts([string[]]@('Q','J','10','9','8')))
    $script:State.CurrentTableLeader = 0
    $repAmb = Repair-ObservedOpponentPlay -ActorSeat 2 -RawRanks @('K','Q','J','10') -HudDelta 0
    if ($repAmb.Repaired) { throw "TEST_10b should NOT guess when 2 straight completions beat Q J 10 9 8!" }
    $script:State.CurrentTableMove = [DouDizhuAI]::ParsePlayedCards([DouDizhuAI]::RanksToCounts([string[]]@('K','Q','J','10','9')))
    $repStr = Repair-ObservedOpponentPlay -ActorSeat 2 -RawRanks @('K','Q','J','10') -HudDelta 0
    if (-not $repStr.Repaired -or ($repStr.Ranks -join ' ') -ne 'A K Q J 10') {
        throw "TEST_10b straight unique repair failed: Repaired=$($repStr.Repaired) Ranks=$($repStr.Ranks -join ' ')"
    }

    # TEST 10c: Free-lead post-HUD repair (Left plays K K, card K lands BEFORE HUD drops 6->4, then next frame HUD drops 6->4 -> repairs to K K!)
    Reset-MatchState
    $sPre10c = New-FakeScan -Bottom @('3','4','5') -Hand $myHand14 -LL 2 -HudL 6 -HudR 12 -HudM 14 -Turn 2
    [void](Process-ScanResult -ScanRes $sPre10c); [void](Process-ScanResult -ScanRes $sPre10c)
    $sLand10c = New-FakeScan -Bottom @('3','4','5') -Hand $myHand14 -Left @('K') -LL 2 -HudL 6 -HudR 12 -HudM 14 -Turn 2
    [void](Process-ScanResult -ScanRes $sLand10c); [void](Process-ScanResult -ScanRes $sLand10c)
    $sDrop10c = New-FakeScan -Bottom @('3','4','5') -Hand $myHand14 -Left @('K') -LL 2 -HudL 4 -HudR 12 -HudM 14 -Turn 0
    [void](Process-ScanResult -ScanRes $sDrop10c); [void](Process-ScanResult -ScanRes $sDrop10c)
    if (($script:State.LiveLeftRanks -join ' ') -ne 'K K') {
        throw "TEST_10c post-HUD free-lead upgrade failed: got [$($script:State.LiveLeftRanks -join ' ')]"
    }
    # TEST 10d: 1-card animation superset completion (K lands -> next frame K K visible -> MUST upgrade cleanly without StrictMode scalar crash!)
    Reset-MatchState
    [void](Update-OpponentPlayZone -ActorSeat 2 -NewRanks @('K'))
    $upgraded = Update-OpponentPlayZone -ActorSeat 2 -NewRanks @('K','K')
    if (-not $upgraded -or ($script:State.LiveLeftRanks -join ' ') -ne 'K K' -or [int]$script:State.Remaining['K'] -ne 2) {
        throw "TEST_10d superset 1-card completion failed: upgraded=$upgraded Left=[$($script:State.LiveLeftRanks -join ' ')] RemK=$($script:State.Remaining['K'])"
    }
    Write-Output "TEST_10_DUAL_CONSTRAINT_REPAIR: PASS (J J -> K repaired to K K; unique straight repaired to A K Q J 10; post-HUD & animation superset K -> K K both verified)"

    # TEST 11: Clockwise 2-Bid Bidding Phase Recognition & Bayesian Conditional Modeling
    # 11a: Strict Bayesian monotonicity (same borderline 17-card hand: Both Passed MUST have higher Landlord WP than Both Bid!)
    $borderHand = [DouDizhuAI]::RanksToCounts([string[]]@('SML','2','A','A','K','Q','J','10','9','8','7','7','6','5','5','4','3'))
    $advBothPass = $script:DouZero.EvaluateBiddingConditional($borderHand, 2, [int[]]@(0,0,0), [bool[]]@($false,$true,$true), -1, 20)
    $advBothBid  = $script:DouZero.EvaluateBiddingConditional($borderHand, 2, [int[]]@(0,1,1), [bool[]]@($false,$false,$false), 1, 20)
    $wpBothPass  = $advBothPass.TopMoves[0].WinRatePct
    $wpBothBid   = $advBothBid.TopMoves[0].WinRatePct
    if ($wpBothPass -le $wpBothBid + 6.0) {
        throw "TEST_11a Bayesian monotonicity failed: BothPass=$wpBothPass% vs BothBid=$wpBothBid%"
    }
    if ($advBothPass.Headline -notmatch '两家皆弃必成') {
        throw "TEST_11a missing 两家皆弃必成 tag: $($advBothPass.Headline)"
    }

    # 11b: Exact 192912.png scenario (StartBidder=Left[2], Left bid x1, Right passed -> Left retains 2nd-bid right!)
    $adv192912 = $script:DouZero.EvaluateBiddingConditional($borderHand, 2, [int[]]@(0,0,1), [bool[]]@($false,$true,$false), 2, 20)
    if ($adv192912.Subline -notmatch '始:左' -or $adv192912.Subline -notmatch '左抢×1/右弃') {
        throw "TEST_11b subline context mismatch: $($adv192912.Subline)"
    }
    if ($adv192912.TopMoves[0].PatternText -notmatch '约\d+%抢成') {
        throw "TEST_11b expected non-100% lock probability when Left can 2nd-bid, got: $($adv192912.TopMoves[0].PatternText)"
    }

    # 11c: Full Clockwise 2-Bid State-Machine Simulation (Me=StartBidder bids 1 -> Left bids 1 -> Right bids 1 -> returns to Me -> 2nd bid locks!)
    Reset-MatchState
    $strong17 = @('BIG','SML','2','2','A','A','K','K','Q','J','10','9','8','7','6','5','4')
    # Round 1: Me is start bidder (Turn=0, StartBid=0, BidBtn=True)
    $sb1 = New-FakeScan -Hand $strong17 -Turn 0 -HasBadge $false -Bid $true -StartBid 0
    [void](Process-ScanResult -ScanRes $sb1); [void](Process-ScanResult -ScanRes $sb1)
    if ($script:State.GamePhase -ne 'BIDDING' -or $script:State.BidStartSeat -ne 0) {
        throw "TEST_11c Round 1 start bidder lock failed: phase=$($script:State.GamePhase) start=$($script:State.BidStartSeat)"
    }
    # Me clicks Bid -> clockwise turn moves to Left(2), Left bids ("抢夺上位"), then Right(1) bids ("抢夺上位")
    $sb2 = New-FakeScan -Hand $strong17 -Turn 2 -HasBadge $false -Bid $false -StartBid 0 -LeftBid 1
    [void](Process-ScanResult -ScanRes $sb2); [void](Process-ScanResult -ScanRes $sb2)
    $sb3 = New-FakeScan -Hand $strong17 -Turn 1 -HasBadge $false -Bid $false -StartBid 0 -LeftBid 1 -RightBid 1
    [void](Process-ScanResult -ScanRes $sb3); [void](Process-ScanResult -ScanRes $sb3)
    # Turn returns to Me(0) with BidBtn=True -> MUST auto-infer BidCounts[0]=1 and display "二次锁死必成"!
    $sb4 = New-FakeScan -Hand $strong17 -Turn 0 -HasBadge $false -Bid $true -StartBid 0 -LeftBid 1 -RightBid 1
    [void](Process-ScanResult -ScanRes $sb4); [void](Process-ScanResult -ScanRes $sb4)
    Update-UI
    if ($script:State.BidCounts[0] -ne 1 -or $script:State.BidCounts[2] -ne 1 -or $script:State.BidCounts[1] -ne 1) {
        throw "TEST_11c bid counts wrong: Me=$($script:State.BidCounts[0]) L=$($script:State.BidCounts[2]) R=$($script:State.BidCounts[1])"
    }
    if ($script:State.LastAdvice.Headline -notmatch '二次锁死必成') {
        throw "TEST_11c expected 二次锁死必成 on Me's 2nd bid turn, got: $($script:State.LastAdvice.Headline)"
    }
    if ($script:UI['TxtLandlord'].Text -ne '夺权阶段') {
        throw "TEST_11c UI header badge should show 夺权阶段, got: $($script:UI['TxtLandlord'].Text)"
    }
    Write-Output ("TEST_11_BIDDING_BAYESIAN_CLOCKWISE: PASS (BothPass={0:F1}% vs BothBid={1:F1}% | 192912={2} | 2ndBid={3})" -f $wpBothPass, $wpBothBid, $adv192912.TopMoves[0].PatternText, $script:State.LastAdvice.Headline)

    # TEST 12: Anti-Capture Toggle Switch (WDA_EXCLUDEFROMCAPTURE <-> WDA_NONE) & Self-Occlusion Mask
    if (-not [bool]$script:UI['ChkAntiCapture'].IsChecked) { throw "TEST_12 ChkAntiCapture should default to ON" }
    $interopTest = New-Object System.Windows.Interop.WindowInteropHelper($script:Window)
    $testHwnd = $interopTest.EnsureHandle()
    $okOn  = [NativeOverlayHelper]::SetAntiCapture($testHwnd, $true)
    $okOff = [NativeOverlayHelper]::SetAntiCapture($testHwnd, $false)
    $okRe  = [NativeOverlayHelper]::SetAntiCapture($testHwnd, $true)
    if (-not ($okOn -and $okOff -and $okRe)) {
        throw "TEST_12 SetAntiCapture live toggle failed: on=$okOn off=$okOff reOn=$okRe"
    }
    $probeRect = New-Object System.Drawing.Rectangle(0, 0, 240, 160)
    $maskTest  = New-Object System.Drawing.Rectangle(20, 20, 100, 60)
    $srMask = $script:Vision.CaptureAndScan($probeRect, $false, $maskTest)
    if ($null -eq $srMask) { throw "TEST_12 CaptureAndScan with overlayMask failed" }
    Write-Output "TEST_12_ANTICAPTURE_TOGGLE_AND_MASK: PASS (WDA ON/OFF/ON verified + overlay self-mask OK)"

    # TEST 13: USER PHOTO REGRESSION (AntiCapture OFF covering Bottom3) — MUST still lock 20-card hand & solve PLAY immediately!
    Reset-MatchState
    # 13a: Button flicker on Round 1 (no opponent turn/bid) MUST NOT falsely trigger "二次锁死必成"!
    $h17Photo = @('BIG','2','2','A','A','K','Q','J','10','10','9','6','5','5','4','3','3')
    $fB1 = New-FakeScan -Hand $h17Photo -Turn 0 -HasBadge $false -Bid $true  -StartBid 0
    $fB2 = New-FakeScan -Hand $h17Photo -Turn 0 -HasBadge $false -Bid $false -StartBid 0
    [void](Process-ScanResult -ScanRes $fB1); [void](Process-ScanResult -ScanRes $fB1)
    [void](Process-ScanResult -ScanRes $fB2)
    [void](Process-ScanResult -ScanRes $fB1)
    if ($script:State.BidCounts[0] -ne 0) {
        throw "TEST_13a button flicker falsely incremented BidCounts[0] to $($script:State.BidCounts[0])!"
    }
    # 13b: Bidding finishes -> Me wins Landlord (20 cards, LL=0, HasBadge=True, Turn=0), Bottom3 COMPLETELY COVERED (@())!
    $h20Photo = @('BIG','2','2','A','A','K','Q','J','10','10','10','9','6','5','5','4','4','3','3','3')
    $fPlayNoBot = New-FakeScan -Bottom @() -Hand $h20Photo -LL 0 -HudL 17 -HudR 17 -HudM 20 -Turn 0 -HasBadge $true -Bid $false
    [void](Process-ScanResult -ScanRes $fPlayNoBot); [void](Process-ScanResult -ScanRes $fPlayNoBot)
    Update-UI
    $remTot13 = (Get-BoardAnalysis -Remaining $script:State.Remaining).TotalRemaining
    if (-not $script:State.HandLocked -or $script:State.GamePhase -ne 'PLAYING' -or $remTot13 -ne 34) {
        throw "TEST_13b failed to transition into PLAYING without Bottom3: HandLocked=$($script:State.HandLocked) Phase=$($script:State.GamePhase) Rem=$remTot13"
    }
    if ($null -eq $script:State.LastAdvice -or $script:State.LastAdvice.Mode -ne 'PLAY' -or $script:State.LastAdvice.Headline -match '夺权') {
        throw "TEST_13b stuck on bidding advice after Landlord won: $($script:State.LastAdvice.Mode) | $($script:State.LastAdvice.Headline)"
    }
    Write-Output "TEST_13_PLAY_WITHOUT_BOTTOM3_AND_FLICKER_GUARD: PASS (Phase=PLAYING Rem=34 Advice=$($script:State.LastAdvice.Headline))"

    # TEST 14: Native WindowChrome + Hardware Uniform Alpha + Aspect-Locked Resize + Background AsyncVisionWorker
    if ($script:Window.AllowsTransparency -ne $false -or $script:Window.ResizeMode -ne [System.Windows.ResizeMode]::CanResize) {
        throw "TEST_14 expected native WindowChrome (AllowsTransparency=False, CanResize)"
    }
    $interop14 = New-Object System.Windows.Interop.WindowInteropHelper($script:Window)
    $hwnd14 = $interop14.EnsureHandle()
    $script:ResizeHook.Attach($hwnd14)
    [NativeOverlayHelper]::EnableNativeRoundedCorners($hwnd14)
    $alphaOk = [NativeOverlayHelper]::SetWindowAlpha($hwnd14, 0.85)
    $ac14Ok  = [NativeOverlayHelper]::SetAntiCapture($hwnd14, $true)
    if (-not ($alphaOk -and $ac14Ok)) {
        throw "TEST_14 hardware alpha ($alphaOk) + anti-capture ($ac14Ok) combo failed!"
    }
    # Verify WM_SIZING aspect-ratio lock helper cleanly computes locked rect on Right(2) & Bottom(6) drags
    $memRect = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(16)
    try {
        [System.Runtime.InteropServices.Marshal]::WriteInt32($memRect, 0, 100)
        [System.Runtime.InteropServices.Marshal]::WriteInt32($memRect, 4, 100)
        [System.Runtime.InteropServices.Marshal]::WriteInt32($memRect, 8, 900)  # width 800
        [System.Runtime.InteropServices.Marshal]::WriteInt32($memRect, 12, 300) # arbitrary height
        [NativeOverlayHelper]::AdjustSizingRect($memRect, 2, 2.0, 380, 1400)
        $rw = [System.Runtime.InteropServices.Marshal]::ReadInt32($memRect, 8) - [System.Runtime.InteropServices.Marshal]::ReadInt32($memRect, 0)
        $rh = [System.Runtime.InteropServices.Marshal]::ReadInt32($memRect, 12) - [System.Runtime.InteropServices.Marshal]::ReadInt32($memRect, 4)
        if ($rw -ne 800 -or $rh -ne 400) { throw "TEST_14 AdjustSizingRect right-edge failed: got ${rw}x${rh}, expected 800x400" }
    } finally {
        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($memRect)
    }
    # Verify pixel-exact aspect ratios across Normal, LogExpanded, and Collapsed modes
    Sync-WindowAspectHeight -TargetWidth 610
    $hNorm = $script:Window.Height
    $script:UI['LogListBox'].Height = 126
    Sync-WindowAspectHeight -TargetWidth 610
    $hExp = $script:Window.Height
    $script:UI['LogListBox'].Height = 42
    $script:UI['MainBody'].Visibility = [System.Windows.Visibility]::Collapsed
    Sync-WindowAspectHeight -TargetWidth 610
    $hCol = $script:Window.Height
    $script:UI['MainBody'].Visibility = [System.Windows.Visibility]::Visible
    Sync-WindowAspectHeight -TargetWidth 610
    if (-not ($hCol -lt $hNorm -and $hNorm -lt $hExp)) {
        throw "TEST_14 aspect-height ordering invalid: Collapsed=$hCol Normal=$hNorm LogExp=$hExp"
    }
    # Verify AsyncVisionWorker runs off UI thread and returns a valid TableScanResult
    $wErr = $null
    $script:VisionWorker.Configure((New-Object System.Drawing.Rectangle(0, 0, 240, 160)), [System.Drawing.Rectangle]::Empty, $false, $false, 35)
    $script:VisionWorker.Start()
    $gotRes = $null
    for ($k = 0; $k -lt 40; $k++) {
        Start-Sleep -Milliseconds 25
        $gotRes = $script:VisionWorker.TryTakeResult([ref]$wErr)
        if ($null -ne $gotRes) { break }
    }
    $script:VisionWorker.Stop()
    if ($null -eq $gotRes -or (-not [string]::IsNullOrEmpty($wErr))) {
        throw "TEST_14 AsyncVisionWorker failed: gotRes=$($null -ne $gotRes) err=$wErr"
    }
    Write-Output "TEST_14_WINDOWCHROME_ALPHA_ASPECT_AND_ASYNC_WORKER: PASS (H: Col=$hCol < Norm=$hNorm < LogExp=$hExp | Alpha+WDA OK | AsyncWorker=$($gotRes.ElapsedMs)ms)"

    # TEST 15: Pre-Select HUD-Count Stability Guard + Neural 99.5% Cap (Zero Fake 100.0% Fluctuation!)
    if ([DouZeroEngine]::QToWinRatePct(1.25) -ne 99.5 -or [DouZeroEngine]::QToWinRatePct(-1.25) -ne 0.5) {
        throw "TEST_15 QToWinRatePct must clamp neural estimates to [0.5, 99.5], got high=$([DouZeroEngine]::QToWinRatePct(1.25)) low=$([DouZeroEngine]::QToWinRatePct(-1.25))"
    }
    Reset-MatchState
    $h7 = @('A','A','A','J','10','10','10')
    $s7Ok = New-FakeScan -Bottom @('K','2','9') -Hand $h7 -LL 2 -HudL 10 -HudR 14 -HudM 7 -Turn 0
    [void](Process-ScanResult -ScanRes $s7Ok); [void](Process-ScanResult -ScanRes $s7Ok)
    # Lock hand manually (since 7 < 15 mid-game) then simulate pre-selecting 4 cards -> OCR temporarily returns only 4 cards while HudM is still 7!
    $script:State.HandLocked = $true; $script:State.HudMyLocked = $true; $script:State.LiveMyCount = 7; $script:State.LiveMyHand = $h7
    $s4Lift = New-FakeScan -Bottom @('K','2','9') -Hand @('J','10','10','10') -LL 2 -HudL 10 -HudR 14 -HudM 7 -Turn 0
    [void](Process-ScanResult -ScanRes $s4Lift); [void](Process-ScanResult -ScanRes $s4Lift)
    if ($script:State.LiveMyHand.Count -ne 7) {
        throw "TEST_15 HUD-count guard failed: LiveMyHand shrunk to $($script:State.LiveMyHand.Count) while HudM=7!"
    }
    if ($null -ne $script:State.LastAdvice -and $script:State.LastAdvice.WinRatePct -ge 100.0) {
        throw "TEST_15 produced fake 100.0% while 7 cards remained in hand!"
    }
    Write-Output "TEST_15_PRESELECT_GUARD_AND_995_CAP: PASS (LiveMyHand held steady at 7 cards during lift; neural WP capped at 99.5%)"

    # TEST 16: Internal-Gap Straight/PairStraight Auto-Repair (K Q J 9 8 7 -> K Q J 10 9 8 7, J J 9 9 -> J J 10 10 9 9) + Illegal Quarantine + GameOver Guard
    Reset-MatchState
    # 16a: MyPlayed K Q J 9 8 7 -> repairs to K Q J 10 9 8 7 (顺子)
    $sInit16 = New-FakeScan -Bottom @('3','4','5') -Hand @('BIG','2','2','A','K','Q','J','10','9','8','7','6','6','5','4','3','3') -LL 2 -HudL 17 -HudR 17 -HudM 17 -Turn 0
    [void](Process-ScanResult -ScanRes $sInit16); [void](Process-ScanResult -ScanRes $sInit16)
    $sMyStr = New-FakeScan -Bottom @('3','4','5') -Hand @('BIG','2','2','A','6','6','5','4','3','3') -MyPlay @('K','Q','J','9','8','7') -LL 2 -HudL 17 -HudR 17 -HudM 10 -Turn 2
    [void](Process-ScanResult -ScanRes $sMyStr); [void](Process-ScanResult -ScanRes $sMyStr)
    if (($script:State.LiveMyPlayRanks -join ' ') -ne 'K Q J 10 9 8 7') {
        throw "TEST_16a MyPlayed K Q J 9 8 7 failed to repair to K Q J 10 9 8 7: got [$($script:State.LiveMyPlayRanks -join ' ')]"
    }
    # 16b: Left plays Q J 9 8 -> then superset K Q J 9 8 -> MUST repair to K Q J 10 9 8 & never pollute ActionHistory with invalid Q J 9 8!
    Reset-MatchState
    $script:State.CurrentTableMove = [DouDizhuAI]::ParsePlayedCards([DouDizhuAI]::RanksToCounts([string[]]@('8','7','6','5','4','3')))
    $script:State.CurrentTableLeader = 0
    [void](Update-OpponentPlayZone -ActorSeat 2 -NewRanks @('Q','J','9','8'))
    if ($script:State.ActionHistory.Count -ne 0) { throw "TEST_16b invalid Q J 9 8 leaked into ActionHistory!" }
    [void](Update-OpponentPlayZone -ActorSeat 2 -NewRanks @('K','Q','J','9','8'))
    if (($script:State.LiveLeftRanks -join ' ') -ne 'K Q J 10 9 8' -or $script:State.ActionHistory.Count -ne 1) {
        throw "TEST_16b superset K Q J 9 8 failed repair: Left=[$($script:State.LiveLeftRanks -join ' ')] Hist=$($script:State.ActionHistory.Count)"
    }
    # 16c: Pair-straight internal missing pair: J J 9 9 -> J J 10 10 9 9!
    Reset-MatchState
    $repPS = Repair-ObservedOpponentPlay -ActorSeat 2 -RawRanks @('J','J','9','9') -HudDelta 6
    if (-not $repPS.Repaired -or ($repPS.Ranks -join ' ') -ne 'J J 10 10 9 9') {
        throw "TEST_16c pair-straight J J 9 9 repair failed: got [$($repPS.Ranks -join ' ')]"
    }
    # 16d: GAME_OVER must NOT immediately re-wake on the SAME old lingering Bottom3!
    Reset-MatchState
    Set-BottomCardsAuto -CardRanks @('K','2','9')
    Enter-GameOverState -Reason '我方已出完手牌'
    $sLingering = New-FakeScan -Bottom @('K','2','9') -Hand @() -LL 2 -HudL 10 -HudR 14 -HudM 0 -Turn -1
    [void](Process-ScanResult -ScanRes $sLingering); [void](Process-ScanResult -ScanRes $sLingering)
    if ($script:State.GamePhase -ne 'GAME_OVER') {
        throw "TEST_16d GAME_OVER falsely re-woke on identical lingering Bottom3!"
    }
    # 16e: Bottom-3 fly-in as Landlord (HudM=20) must NOT falsely log MyPlayed!
    Reset-MatchState
    $sLL20 = New-FakeScan -Bottom @('2','BIG','K') -Hand @('BIG','SML','2','2','2','2','K','K','Q','J','10','9','9','6','6','5','4','4','3','3') -MyPlay @('BIG') -LL 0 -HudL 17 -HudR 17 -HudM 20 -Turn -1
    [void](Process-ScanResult -ScanRes $sLL20); [void](Process-ScanResult -ScanRes $sLL20)
    if ($script:State.ActionHistory.Count -ne 0) {
        throw "TEST_16e bottom-3 fly-in falsely logged MyPlayed while HudM=20!"
    }
    Write-Output "TEST_16_INTERNAL_GAP_QUARANTINE_AND_LIFECYCLE: PASS (KQJ987->KQJ10987 | KQJ98->KQJ1098 | JJ99->JJ101099 | GameOver & FlyIn guards OK)"

    # TEST 17: v6.4.2 Real-Recording Regression Suite (Occluded Bomb A->AAAA repair, GAME_OVER Right=0 no thrash, Lobby/Deal no false triggers)
    # 17a: Occluded 4-card bomb A A A A (seen as single A while beating Single 2, HudDelta=4 or 5) -> MUST repair to A A A A!
    Reset-MatchState
    Set-BottomCardsAuto -CardRanks @('4','3','2')
    Set-LandlordSeatInternal -Seat 2 -Force $true
    $script:State.HandLocked = $true; $script:State.GamePhase = 'PLAYING'
    $script:State.LiveMyHand = @('BIG','SML','2','2','10','10','10','9','8','7','7','6','6','6','5','4')
    $script:State.HudLeftLocked = $true; $script:State.LeftCardCount = 5; $script:State.PrePlayHudLeftCount = 9
    $script:State.CurrentTableMove = [DouDizhuAI]::ParsePlayedCards([DouDizhuAI]::RanksToCounts([string[]]@('2')))
    $script:State.CurrentTableLeader = 1
    [void](Update-OpponentPlayZone -ActorSeat 2 -NewRanks @('A'))
    if (($script:State.LiveLeftRanks -join ' ') -ne 'A A A A' -or $script:State.CurrentTableMove.Type -ne [MoveType]::Bomb) {
        throw "TEST_17a occluded bomb A->AAAA repair failed: Left=[$($script:State.LiveLeftRanks -join ' ')] Type=$($script:State.CurrentTableMove.Type)"
    }
    # 17b: GAME_OVER when Right hits 0 cards while My hand still has 16 cards & same Bottom3 -> MUST stay GAME_OVER (zero thrashing!)
    Reset-MatchState
    Set-BottomCardsAuto -CardRanks @('4','3','2')
    $script:State.HandLocked = $true; $script:State.GamePhase = 'PLAYING'
    $script:State.LiveMyHand = @('BIG','SML','2','2','10','10','10','9','8','7','7','6','6','6','5','4')
    Enter-GameOverState -Reason '右家已出完手牌'
    $sVic = New-FakeScan -Bottom @('4','3','2') -Hand @('BIG','SML','2','2','10','10','10','9','8','7','7','6','6','6','5','4') -LL 2 -HudL 4 -HudR 0 -HudM 16 -Turn -1
    for ($k = 0; $k -lt 4; $k++) { [void](Process-ScanResult -ScanRes $sVic) }
    if ($script:State.GamePhase -ne 'GAME_OVER') {
        throw "TEST_17b GAME_OVER thrashed back to $($script:State.GamePhase) while Right=0 on VICTORY screen!"
    }
    # 17c: Lobby & dealing animation (H=0..5 with flying card M=2 and lobby LL=2/Bid=True) must NOT lock Landlord, BIDDING, or MyPlayed!
    Reset-MatchState
    $sLobby = New-FakeScan -Bottom @() -Hand @() -LL 2 -Bid $true -HasBadge $false
    [void](Process-ScanResult -ScanRes $sLobby); [void](Process-ScanResult -ScanRes $sLobby)
    if ($script:State.LandlordLocked -or $script:State.GamePhase -eq 'BIDDING') {
        throw "TEST_17c lobby frame falsely set LandlordLocked=$($script:State.LandlordLocked) Phase=$($script:State.GamePhase)"
    }
    $sDeal = New-FakeScan -Bottom @() -Hand @('6','10','9','8','2') -MyPlay @('2') -LL -1 -HasBadge $false
    [void](Process-ScanResult -ScanRes $sDeal); [void](Process-ScanResult -ScanRes $sDeal)
    if ($script:State.ActionHistory.Count -ne 0 -or $script:State.HandLocked) {
        throw "TEST_17c deal animation falsely logged MyPlayed or locked hand!"
    }
    Write-Output "TEST_17_V642_BOMB_REPAIR_GAMEOVER_AND_DEAL_GUARDS: PASS (A->AAAA bomb repair | Right=0 no GAME_OVER thrash | Lobby & Deal clean)"

    # TEST 18: 1-Click Anonymized Diagnostic Report Export & Username/Path Sanitization
    $tmpRep = Join-Path $env:TEMP ("huandai-diag-test-{0}.txt" -f [Guid]::NewGuid().ToString('N'))
    try {
        $script:State.LastWorkerErrMsg = "Sample path $([Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile))\secret.txt"
        $outRep = Export-DiagnosticReport -OutPath $tmpRep
        if (-not (Test-Path $outRep)) { throw "TEST_18 report file not created!" }
        $repTxt = [System.IO.File]::ReadAllText($outRep, [System.Text.UTF8Encoding]::new($false))
        $uName = [Environment]::UserName
        if ($repTxt -notmatch 'v6\.4\.3' -or $repTxt -notmatch 'issues/new' -or $repTxt -notmatch 'C:\\Users\\<USER>') {
            throw "TEST_18 missing expected header or sanitized path marker!"
        }
        if (-not [string]::IsNullOrWhiteSpace($uName) -and $uName.Length -ge 2 -and $repTxt.Contains($uName)) {
            throw "TEST_18 privacy leak: report still contained local username!"
        }
        Write-Output "TEST_18_ANONYMIZED_DIAG_EXPORT: PASS (Header + GitHub Issue guide + 0 username/path leaks)"
    } finally {
        if (Test-Path $tmpRep) { Remove-Item $tmpRep -Force -ErrorAction SilentlyContinue }
    }

    Reset-MatchState
    Write-Output 'ALL_V6_TESTS_PASSED'
    exit 0
}

Load-AppConfig
Update-GameWindowTarget
$script:UI['SliderOpacity'].Value = $script:State.OpacityVal
$script:UI['TxtOpacityPct'].Text = "$([int][Math]::Round($script:State.OpacityVal * 100))%"
$script:UI['ChkAntiCapture'].IsChecked = [bool]$script:State.AntiCapture
$acTag = if ($script:State.AntiCapture) { '防录屏:开' } else { '防录屏:关' }
Write-DiagLog -Level 'INFO' -Message "=== Session Start V6.4.3 | Target=$($script:State.TargetLabel) | AntiCapture=$($script:State.AntiCapture) | Opacity=$($script:State.OpacityVal) | Width=$($script:State.WindowWidth) | DouZeroLoaded=$($script:DouZero.IsLoaded) ==="
Add-PlayLog -Text "🤖 环带斗牌求解器就绪 · [$($script:State.TargetLabel)] · $acTag" -AccentHex '#38BDF8'
Update-UI
Sync-WindowAspectHeight -TargetWidth ([double]$script:State.WindowWidth)

$workArea = [System.Windows.SystemParameters]::WorkArea
$script:Window.Left = [Math]::Max(20, $workArea.Right - $script:Window.Width - 14)
$script:Window.Top = 10

Sync-VisionWorkerConfig
$script:VisionWorker.Start()
$script:ScanTimer.Start()
try {
    [void]$script:Window.ShowDialog()
} finally {
    $script:ScanTimer.Stop()
    $script:VisionWorker.Stop()
    Save-AppConfig
}
