param(
    [string]$OutputPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path $PSScriptRoot -Parent
$srcDir   = Join-Path $repoRoot 'src'
$modelDir = Join-Path $repoRoot 'models'
$distDir  = Join-Path $repoRoot 'dist'

if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    $OutputPath = Join-Path $distDir '环带斗牌求解器.exe'
}

$cscPath = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $cscPath)) {
    throw "未找到 Windows 内置 .NET Framework 4.x 编译器：$cscPath"
}

$wpfDir = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\WPF'
$smaDll = [System.Management.Automation.PowerShell].Assembly.Location
if (-not (Test-Path $smaDll)) {
    throw "未找到 System.Management.Automation.dll：$smaDll"
}

$outDir = Split-Path $OutputPath -Parent
if (-not (Test-Path $outDir)) {
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
}

# Compress ONNX weights with GZip in a temporary staging directory to keep the single EXE compact
$stageDir = Join-Path $env:TEMP ('huandai-build-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

try {
    $modelNames = @('landlord.onnx', 'landlord_up.onnx', 'landlord_down.onnx')
    $resArgs = New-Object System.Collections.Generic.List[string]

    foreach ($m in $modelNames) {
        $srcModel = Join-Path $modelDir $m
        if (-not (Test-Path $srcModel)) {
            throw "缺少模型文件：$srcModel"
        }
        $gzPath = Join-Path $stageDir ($m + '.gz')
        $inStream = [System.IO.File]::OpenRead($srcModel)
        try {
            $outStream = [System.IO.File]::Create($gzPath)
            try {
                $gzip = New-Object System.IO.Compression.GZipStream($outStream, [System.IO.Compression.CompressionLevel]::Optimal)
                try {
                    $inStream.CopyTo($gzip)
                } finally {
                    $gzip.Dispose()
                }
            } finally {
                $outStream.Dispose()
            }
        } finally {
            $inStream.Dispose()
        }
        $resArgs.Add("/resource:$gzPath,$m.gz")
    }

    $ps1Path = Join-Path $srcDir 'huandai-helper.ps1'
    $icoPath = Join-Path $srcDir 'app.ico'
    $manPath = Join-Path $srcDir 'app.manifest'

    $resArgs.Add("/resource:$ps1Path,huandai-helper.ps1")
    $resArgs.Add("/resource:$icoPath,app.ico")

    $cscArgs = @(
        '/nologo',
        '/target:winexe',
        '/platform:x64',
        '/optimize+',
        '/utf8output',
        "/win32icon:$icoPath",
        "/win32manifest:$manPath",
        "/out:$OutputPath",
        '/reference:System.dll',
        '/reference:System.Core.dll',
        '/reference:System.Drawing.dll',
        '/reference:System.Windows.Forms.dll',
        '/reference:System.Xaml.dll',
        "/reference:$(Join-Path $wpfDir 'PresentationCore.dll')",
        "/reference:$(Join-Path $wpfDir 'PresentationFramework.dll')",
        "/reference:$(Join-Path $wpfDir 'WindowsBase.dll')",
        "/reference:$smaDll"
    ) + $resArgs.ToArray() + @(
        (Join-Path $srcDir 'Program.cs'),
        (Join-Path $srcDir 'HuandaiVision.cs'),
        (Join-Path $srcDir 'DouDizhuAI.cs'),
        (Join-Path $srcDir 'DouZeroPure.cs')
    )

    Write-Host "[Build] Compiling single-file EXE with Windows native csc.exe..."
    & $cscPath @cscArgs
    if ($LASTEXITCODE -ne 0) {
        throw "csc.exe 编译失败（退出码 $LASTEXITCODE）"
    }

    $fi = Get-Item $OutputPath
    $hash = (Get-FileHash $OutputPath -Algorithm SHA256).Hash
    Write-Host ("[Build] SUCCESS: {0} ({1:N2} MB)" -f $fi.FullName, ($fi.Length / 1MB))
    Write-Host ("[Build] SHA-256: {0}" -f $hash)
} finally {
    if (Test-Path $stageDir) {
        Remove-Item $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
