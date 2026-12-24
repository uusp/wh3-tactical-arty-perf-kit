param(
    [ValidateSet('1','2','3','4','0')]
    [string]$Choice,
    [string]$GameRoot = ''
)

$ErrorActionPreference = 'Stop'
$LocalRoot = $PSScriptRoot

function Resolve-WH3GameRoot {
    param([string]$Override)
    if ($Override -and (Test-Path -LiteralPath (Join-Path $Override 'Warhammer3.exe'))) {
        return $Override
    }
    # Auto-detect via Steam registry + libraryfolders.vdf
    $steamPath = $null
    foreach ($reg in @('HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam')) {
        if (Test-Path $reg) {
            $val = (Get-ItemProperty -Path $reg -ErrorAction SilentlyContinue).SteamPath
            if (-not $val) { $val = (Get-ItemProperty -Path $reg -ErrorAction SilentlyContinue).InstallPath }
            if ($val -and (Test-Path -LiteralPath $val)) { $steamPath = $val.Replace('/', '\'); break }
        }
    }
    $candidates = @()
    if ($steamPath) {
        $candidates += (Join-Path $steamPath 'steamapps\common\Total War WARHAMMER III')
        $vdf = Join-Path $steamPath 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $vdf) {
            $raw = Get-Content -LiteralPath $vdf -Raw -Encoding UTF8
            foreach ($m in [regex]::Matches($raw, '"path"\s+"([^"]+)"')) {
                $lib = $m.Groups[1].Value -replace '\\\\', '\'
                $candidates += (Join-Path $lib 'steamapps\common\Total War WARHAMMER III')
            }
        }
    }
    foreach ($drv in @('C','D','E','F','G','H')) {
        $candidates += "${drv}:\SteamLibrary\steamapps\common\Total War WARHAMMER III"
        $candidates += "${drv}:\Steam\steamapps\common\Total War WARHAMMER III"
    }
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath (Join-Path $c 'Warhammer3.exe')) { return $c }
    }
    throw '未能自动定位 Warhammer3.exe，请打开脚本在顶部填写 $GameRoot = "你的战锤3安装目录"'
}

if (Get-Process -Name 'Warhammer3' -ErrorAction SilentlyContinue) {
    throw '检测到 Warhammer3.exe 正在运行，请先退出游戏再切换预设！'
}

$GameRoot = Resolve-WH3GameRoot -Override $GameRoot
$DataDir  = Join-Path $GameRoot 'data'
$VanillaSnapPath = Join-Path $LocalRoot '_vanilla_data_packs.json'
$DeployedPath    = Join-Path $LocalRoot '_deployed_packs.json'

# First-run safety snapshot: record all CA official packs (PFH ptype 0/1/2 or manifest.txt) so vanilla files are NEVER touched
if (-not (Test-Path -LiteralPath $VanillaSnapPath)) {
    $manifestFile = Join-Path $DataDir 'manifest.txt'
    $vanillaList = @()
    if (Test-Path -LiteralPath $manifestFile) {
        foreach ($line in (Get-Content -LiteralPath $manifestFile)) {
            $parts = $line -split '\t'
            if ($parts.Count -ge 1 -and $parts[0].Trim()) { $vanillaList += $parts[0].Trim() }
        }
    }
    if ($vanillaList.Count -eq 0) {
        # Fallback: inspect PFH header ptype (0=Boot, 1=Release, 2=Patch)
        foreach ($f in (Get-ChildItem -LiteralPath $DataDir -Filter '*.pack')) {
            $fs = [System.IO.File]::OpenRead($f.FullName)
            try {
                if ($fs.Length -ge 8) {
                    $buf = New-Object byte[] 8
                    [void]$fs.Read($buf, 0, 8)
                    $magic = [System.Text.Encoding]::ASCII.GetString($buf, 0, 4)
                    $ptype = [System.BitConverter]::ToUInt32($buf, 4) -band 0xF
                    if ($magic -match '^PFH[45]$' -and $ptype -le 2) { $vanillaList += $f.Name }
                }
            } finally { $fs.Dispose() }
        }
    }
    $vanillaList | Sort-Object -Unique | ConvertTo-Json | Set-Content -LiteralPath $VanillaSnapPath -Encoding UTF8
    Write-Host ("首次运行：已建立原版白名单保护快照 ({0} 个官方文件)" -f $vanillaList.Count) -ForegroundColor Cyan
}

$VanillaSnap = Get-Content -LiteralPath $VanillaSnapPath -Raw -Encoding UTF8 | ConvertFrom-Json

$Presets = [ordered]@{
    '1' = @{ Folder = '01_主力合集_超凡帝国'; Used = 'used_mods_01_主力超凡帝国.txt'; Desc = '主力合集·超凡帝国' }
    '2' = @{ Folder = '02_独立换口味_旧世界地图'; Used = 'used_mods_02_旧世界地图.txt'; Desc = '独立换口味·旧世界地图' }
    '3' = @{ Folder = '03_独立换口味_SFO大修'; Used = 'used_mods_03_SFO大修.txt'; Desc = '独立换口味·SFO大修' }
    '4' = @{ Folder = '04_独立换口味_战锤爬塔'; Used = 'used_mods_04_战锤爬塔.txt'; Desc = '独立换口味·战锤爬塔肉鸽' }
    '0' = @{ Folder = $null; Used = $null; Desc = '纯原版（一键撤出本地 Mod）' }
}

if (-not $Choice) {
    Write-Host "=== 全面战争：战锤3 本地多预设硬链接秒切工具 ===" -ForegroundColor Cyan
    Write-Host ("游戏目录: {0}" -f $GameRoot)
    if (Test-Path -LiteralPath $DeployedPath) {
        $cur = Get-Content -LiteralPath $DeployedPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Write-Host ("当前激活: {0} ({1} 个 .pack)" -f $cur.active_preset, $cur.packs.Count) -ForegroundColor Green
    }
    foreach ($k in $Presets.Keys) {
        Write-Host ("  {0} - {1}" -f $k, $Presets[$k].Desc)
    }
    $Choice = (Read-Host '请输入预设编号 (1/2/3/4/0)').Trim()
}

if (-not $Presets.Contains($Choice)) { throw "无效编号: $Choice" }
$TargetPreset = $Presets[$Choice]

# 1. Clean previously linked mod packs (strictly skipping vanilla whitelist)
if (Test-Path -LiteralPath $DeployedPath) {
    $prev = Get-Content -LiteralPath $DeployedPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($p in $prev.packs) {
        if ($VanillaSnap -contains $p) { continue }
        $tp = Join-Path $DataDir $p
        if (Test-Path -LiteralPath $tp) { Remove-Item -LiteralPath $tp -Force }
    }
}

# 2. Link new preset packs via NTFS HardLink (zero extra disk usage when on same drive; auto-fallback to Copy across drives)
$NewPacks = @()
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$TwmmUsed = Join-Path $env:APPDATA 'The Creative Assembly\TWMM\games\wh3\used_mods.txt'

if ($TargetPreset.Folder) {
    $SrcDir = Join-Path $LocalRoot $TargetPreset.Folder
    if (-not (Test-Path -LiteralPath $SrcDir)) {
        New-Item -ItemType Directory -Path $SrcDir -Force | Out-Null
        Write-Host ("已自动创建预设目录: {0}，请将对应 .pack 放入后再运行。" -f $SrcDir) -ForegroundColor Yellow
    }
    foreach ($f in (Get-ChildItem -LiteralPath $SrcDir -Filter '*.pack')) {
        if ($VanillaSnap -contains $f.Name) { throw "安全拦截：禁止覆盖原版文件 $($f.Name)" }
        $dst = Join-Path $DataDir $f.Name
        if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force }
        try { New-Item -ItemType HardLink -Path $dst -Target $f.FullName -ErrorAction Stop | Out-Null }
        catch { Copy-Item -LiteralPath $f.FullName -Destination $dst -Force }
        $NewPacks += $f.Name
    }
    $UsedSrc = Join-Path $LocalRoot $TargetPreset.Used
    if (Test-Path -LiteralPath $UsedSrc) {
        Copy-Item -LiteralPath $UsedSrc -Destination (Join-Path $GameRoot 'used_mods.txt') -Force
        $packNames = Get-Content -LiteralPath $UsedSrc -Encoding UTF8 | Where-Object { $_ -match '^mod "(.+)";$' } | ForEach-Object {
            [regex]::Match($_, '^mod "(.+)";$').Groups[1].Value
        }
        New-Item -ItemType Directory -Path (Split-Path $TwmmUsed -Parent) -Force | Out-Null
        $twmmLines = $packNames | ForEach-Object { "mod `"$(Join-Path $DataDir $_)`";" }
        [System.IO.File]::WriteAllText($TwmmUsed, ($twmmLines -join "`r`n") + "`r`n", $Utf8NoBom)
    }
    $ActiveName = $TargetPreset.Folder
} else {
    [System.IO.File]::WriteAllText((Join-Path $GameRoot 'used_mods.txt'), '', $Utf8NoBom)
    if (Test-Path -LiteralPath $TwmmUsed) { [System.IO.File]::WriteAllText($TwmmUsed, '', $Utf8NoBom) }
    $ActiveName = '00_纯原版'
}

@{
    active_preset = $ActiveName
    deployed_at   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    packs         = $NewPacks
} | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $DeployedPath -Encoding UTF8

Write-Host ("切换完成！当前预设: {0} (共挂载 {1} 个 Mod，原版文件 100% 完好)" -f $ActiveName, $NewPacks.Count) -ForegroundColor Green
