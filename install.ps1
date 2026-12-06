#Requires -Version 5.1
<#
.SYNOPSIS
  dsh-superagent 的 Windows 安装器：在 WSL2 里装好并运行 dshsactl。

.DESCRIPTION
  Windows 上没有 bash / tmux，本项目的运行时跑在 WSL2（Ubuntu）里。这个脚本：
    1. 检查 wsl.exe 与 WSL2 发行版
    2. 以 root 在发行版里装系统依赖（curl / git / tmux / procps / python3 / Node.js / pnpm）
    3. 以普通用户跑 install.sh，把 dshsactl 装到 ~/.local/bin
    4. 可选 -Start：立刻 init + start，并用 Windows 浏览器打开面板
    5. 生成 dshsactl.cmd 垫片（转发进 WSL），并把它的目录加进用户 PATH

  不写注册表，不改系统级设置；卸载用 dshsactl uninstall 再手动删垫片。

.PARAMETER Distro
  WSL 发行版名字。默认挑名字以 Ubuntu 开头的第一个，没有就取列表里的第一个。

.PARAMETER WslUser
  用哪个 Linux 用户运行。默认是发行版的默认用户；默认用户是 root 时用这个参数换个普通用户。

.PARAMETER Prefix
  CLI 安装目录（WSL 里的绝对路径，默认 ~/.local）。

.PARAMETER Base
  发布件根地址，默认 GitHub Releases 的 latest/download。

.PARAMETER BootstrapPath
  用本地的 scripts/wsl-bootstrap.sh（离线/开发用），默认从 -Base 下载。

.PARAMETER Start
  安装完成后执行 dshsactl init 与 dshsactl start，并打开面板。

.PARAMETER InstallWsl
  自动执行 wsl --install（会要求管理员权限，通常还需要重启）。

.PARAMETER NoShim
  不生成 dshsactl.cmd 垫片，也不改 PATH。

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1

.EXAMPLE
  .\install.ps1 -Distro Ubuntu-24.04 -Start

.EXAMPLE
  .\install.ps1 -BootstrapPath .\scripts\wsl-bootstrap.sh -Start
#>
[CmdletBinding()]
param(
  [string]$Distro = '',
  [string]$WslUser = '',
  [string]$Prefix = '',
  [string]$Base = 'https://github.com/insky2005/dsh-superagent-ctl/releases/latest/download',
  [string]$BootstrapPath = '',
  [switch]$Start,
  [switch]$InstallWsl,
  [switch]$NoShim
)

$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

function Write-Step {
  param([string]$Message)
  Write-Host "==> $Message" -ForegroundColor Green
}

function Write-Warn {
  param([string]$Message)
  Write-Host "[!] $Message" -ForegroundColor Yellow
}

function Fail {
  param([string]$Message)
  Write-Host "[x] $Message" -ForegroundColor Red
  exit 1
}

# 跑 wsl.exe 并拿到合并后的输出（stderr 合并进来，免得漏错误信息）
function Invoke-WslCapture {
  param([string[]]$Arguments)
  $output = & wsl.exe @Arguments 2>&1
  $code = $LASTEXITCODE
  $parts = @()
  foreach ($item in @($output)) {
    if ($null -eq $item) { continue }
    $parts += $item.ToString()
  }
  $text = ($parts -join "`n") -replace "`0", ''
  return [pscustomobject]@{ ExitCode = $code; Text = $text }
}

function Get-WslDistros {
  $result = Invoke-WslCapture -Arguments @('--list', '--quiet')
  if ($result.ExitCode -ne 0) { return @() }
  $names = @()
  foreach ($line in ($result.Text -split "`r?`n")) {
    $name = $line.Trim()
    if ($name -ne '') { $names += $name }
  }
  return $names
}

function Get-WslVersionOf {
  param([string]$Name)
  $result = Invoke-WslCapture -Arguments @('--list', '--verbose')
  if ($result.ExitCode -ne 0) { return $null }
  foreach ($line in ($result.Text -split "`r?`n")) {
    $match = [regex]::Match($line, '^\s*\*?\s*(?<name>\S+)\s+(?<state>\S+)\s+(?<version>\d)\s*$')
    if ($match.Success -and $match.Groups['name'].Value -eq $Name) {
      return [int]$match.Groups['version'].Value
    }
  }
  return $null
}

# ---------- 0. Windows / WSL 前置检查 ----------

$windowsVersion = [Environment]::OSVersion.Version
if ($windowsVersion.Major -lt 10 -or ($windowsVersion.Major -eq 10 -and $windowsVersion.Build -lt 19041)) {
  Fail "需要 Windows 10 2004+（build 19041+）或 Windows 11（当前：$windowsVersion）"
}

$wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
if (-not $wsl) {
  if ($InstallWsl) {
    Write-Step '启用 WSL（可能需要管理员权限）'
    & wsl.exe --install
    Write-Warn '安装完成后重启 Windows，再重新运行本脚本'
    exit 0
  }
  Fail '没找到 wsl.exe：请用管理员 PowerShell 执行 wsl --install，重启后再运行本脚本；或直接运行本脚本加 -InstallWsl'
}

$distros = @(Get-WslDistros)
if ($distros.Count -eq 0) {
  if ($InstallWsl) {
    Write-Step '安装 WSL2 + Ubuntu'
    & wsl.exe --install -d Ubuntu
    Write-Warn '安装完成后重启 Windows，首次进入 Ubuntu 建好用户名，再重新运行本脚本'
    exit 0
  }
  Fail 'WSL 里还没有发行版：管理员 PowerShell 执行 wsl --install -d Ubuntu，重启后首次进 Ubuntu 建好用户名，再重跑本脚本（加 -InstallWsl 可让本脚本代跑）'
}

if (-not $Distro) {
  $ubuntu = $distros | Where-Object { $_ -like 'Ubuntu*' } | Select-Object -First 1
  if ($ubuntu) { $Distro = $ubuntu } else { $Distro = $distros[0] }
}
if (@($distros) -notcontains $Distro) {
  Fail "没有这个发行版：$Distro（已有：$($distros -join '、')）"
}

$wslVersion = Get-WslVersionOf -Name $Distro
if ($wslVersion -and $wslVersion -ne 2) {
  Write-Warn "$Distro 是 WSL$($wslVersion)；建议升级到 WSL2：wsl --shutdown 后执行 wsl --set-version $Distro 2"
}

$wslArgsBase = @('-d', $Distro)
if ($WslUser) { $wslArgsBase += @('-u', $WslUser) }

$identity = Invoke-WslCapture -Arguments ($wslArgsBase + @('--', 'bash', '-lc', 'printf "%s\n%s\n" "$(id -un)" "$HOME"'))
if ($identity.ExitCode -ne 0) {
  Write-Host $identity.Text
  Fail "无法在 $Distro 里执行 bash：确认发行版能用（wsl -d $Distro），且是 Debian/Ubuntu 系"
}
$identityLines = @($identity.Text -split "`r?`n")
$wslUserActual = ''
$wslHome = ''
if ($identityLines.Count -gt 0) { $wslUserActual = $identityLines[0].Trim() }
if ($identityLines.Count -gt 1) { $wslHome = $identityLines[1].Trim() }
if (-not $wslHome -or $wslHome -notmatch '^/') {
  Fail "读不到 WSL 用户的 HOME（输出：$($identity.Text)）"
}
if ($wslUserActual -eq 'root') {
  Fail 'WSL 默认用户是 root：请用 -WslUser <普通用户> 指定，或按文档在发行版里建一个普通用户'
}

if ($Prefix) {
  if ($Prefix -notmatch '^/') { Fail "-Prefix 要写 WSL 里的绝对路径，例如 /home/$wslUserActual/.local（当前：$Prefix）" }
  if ($Prefix.Contains("'")) { Fail '-Prefix 不能含单引号' }
}

Write-Step "使用 $Distro，Linux 用户：$wslUserActual"

# ---------- 1. 在 WSL 里跑引导脚本 ----------

# 引导脚本优先由 Windows 侧下载：干净发行版里可能还没有 curl
$bootstrapText = $null
if ($BootstrapPath) {
  $resolved = Resolve-Path -LiteralPath $BootstrapPath -ErrorAction SilentlyContinue
  if (-not $resolved) { Fail "找不到 -BootstrapPath：$BootstrapPath" }
  $bootstrapText = [System.IO.File]::ReadAllText($resolved.Path)
} else {
  try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
  $bootstrapFile = Join-Path $env:TEMP 'dshsa-wsl-bootstrap.sh'
  try {
    Write-Step "下载 WSL 引导脚本：$Base/wsl-bootstrap.sh"
    Invoke-WebRequest -Uri "$Base/wsl-bootstrap.sh" -OutFile $bootstrapFile -UseBasicParsing -TimeoutSec 120
    $bootstrapText = [System.IO.File]::ReadAllText($bootstrapFile)
  } catch {
    Write-Warn 'Windows 侧下载失败，改在 WSL 里用 curl 取（要求发行版里已有 curl）'
  }
}

function Invoke-Bootstrap {
  param(
    [ValidateSet('deps', 'user')][string]$Phase,
    [string]$Extra = ''
  )
  $target = "/tmp/dshsactl-bootstrap-$Phase.sh"
  if ($bootstrapText) {
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($bootstrapText))
    $prepare = "printf %s '$b64' | base64 -d > $target"
  } else {
    $prepare = "curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors '$Base/wsl-bootstrap.sh' -o $target"
  }
  $command = "$prepare && DSH_SUPERAGENT_BASE='$Base' bash $target $Phase$Extra"
  if ($Phase -eq 'deps') {
    $arguments = @('-d', $Distro, '-u', 'root', '--', 'bash', '-lc', $command)
  } else {
    $arguments = $wslArgsBase + @('--', 'bash', '-lc', $command)
  }
  & wsl.exe @arguments
  if ($LASTEXITCODE -ne 0) {
    Fail "WSL 里执行 $Phase 阶段失败（退出码 $LASTEXITCODE）"
  }
}

Write-Step '准备系统依赖：curl / git / tmux / procps / python3 / Node.js / pnpm'
Write-Warn '首次安装会下载 Node 与 pnpm，国内网络可能需要几分钟'
Invoke-Bootstrap -Phase 'deps'

$userExtra = ''
if ($Prefix) { $userExtra += " --prefix '$Prefix'" }
if ($Start) { $userExtra += ' --start' }
Write-Step '安装 dshsactl'
Invoke-Bootstrap -Phase 'user' -Extra $userExtra

$cliPath = "$wslHome/.local/bin/dshsactl"
if ($Prefix) { $cliPath = "$Prefix/bin/dshsactl" }

# ---------- 2. Windows 侧垫片：PowerShell 里直接敲 dshsactl ----------

if (-not $NoShim) {
  $shimDir = Join-Path $env:USERPROFILE '.local\bin'
  New-Item -ItemType Directory -Force -Path $shimDir | Out-Null
  $shimPath = Join-Path $shimDir 'dshsactl.cmd'
  $body = @(
    '@echo off',
    'rem generated by dsh-superagent install.ps1: forward dshsactl into WSL2',
    "wsl.exe -d `"$Distro`" -- $cliPath %*"
  )
  [System.IO.File]::WriteAllText($shimPath, (($body -join "`r`n") + "`r`n"), [System.Text.Encoding]::ASCII)

  $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
  if (-not $userPath) { $userPath = '' }
  $entries = @()
  foreach ($entry in ($userPath -split ';')) {
    if ($entry.Trim() -ne '') { $entries += $entry }
  }
  if ($entries -notcontains $shimDir) {
    $entries += $shimDir
    [Environment]::SetEnvironmentVariable('Path', ($entries -join ';'), 'User')
    Write-Step "已把 $shimDir 加入用户 PATH（新开终端生效）"
  }
  if (($env:Path -split ';') -notcontains $shimDir) {
    $env:Path = $env:Path.TrimEnd(';') + ';' + $shimDir
  }
}

# ---------- 3. 收尾 ----------

Write-Step '安装完成'
Write-Host "  发行版：$Distro"
Write-Host "  Linux 用户：$wslUserActual"
Write-Host "  CLI：$cliPath"
Write-Host ''
if ($Start) {
  Write-Host '服务已尝试启动；面板地址看上面的输出，或用 dshsactl open 重新打开。'
} else {
  Write-Host '下一步（PowerShell 或 WSL 终端里都可以）：'
  Write-Host '  dshsactl init     # 首次初始化：拉发布件、建 profile（交互里可选钉钉/CNB/飞书）'
  Write-Host '  dshsactl start    # 后台启动'
  Write-Host '  dshsactl open     # 用 Windows 浏览器打开面板'
  Write-Host '  dshsactl status   # 看运行状态'
}
Write-Host ''
Write-Host '文档：docs/ops/windows.md'
