<#
.SYNOPSIS
    Non-interactive Windows PowerShell launcher for installing Tryton on WSL (Ubuntu/Debian).

.DESCRIPTION
    Automatically installs WSL (if not yet enabled) and the target Ubuntu/Debian distro
    (no manual `wsl --install` or Linux username/password popup required).

    Quick start (default Tryton 7.2):
        irm https://raw.githubusercontent.com/castro-bot/tryton-wsl-installer/main/install-wsl.ps1 | iex

    Install a specific Ubuntu version automatically (e.g. Ubuntu-22.04, Ubuntu-24.04, Ubuntu-26.04):
        $env:WSL_DISTRO = "Ubuntu-22.04"; $env:TRYTON_PORT = "8001"; irm https://raw.githubusercontent.com/castro-bot/tryton-wsl-installer/main/install-wsl.ps1 | iex

    Install a custom-named throwaway distro from a chosen Ubuntu version:
        $env:WSL_BASE_DISTRO = "Ubuntu-24.04"; $env:WSL_DISTRO = "Ubuntu-Tryton-Test"; $env:TRYTON_PORT = "8001"; irm https://raw.githubusercontent.com/castro-bot/tryton-wsl-installer/main/install-wsl.ps1 | iex

    Switch to latest Tryton release:
        $env:TRYTON_SERIES = "latest"; irm https://raw.githubusercontent.com/castro-bot/tryton-wsl-installer/main/install-wsl.ps1 | iex
#>

[CmdletBinding()]
param(
    # Change this default if you want a different Ubuntu release installed on fresh machines
    [string]$BaseDistro = $(if ($env:WSL_BASE_DISTRO) { $env:WSL_BASE_DISTRO } else { "Ubuntu-24.04" }),
    # Target WSL distro name (auto-installed if missing; if empty, uses existing default distro or installs $BaseDistro)
    [string]$Distro = $env:WSL_DISTRO,
    # Linux username created automatically when provisioning a brand-new distro
    [string]$LinuxUser = $env:WSL_USER,

    [string]$TrytonSeries = $(if ($env:TRYTON_SERIES) { $env:TRYTON_SERIES } else { "7.2" }),
    [string]$InstallDir = $env:INSTALL_DIR,
    [string]$DataDir = $env:DATA_DIR,
    [int]$TrytonPort = $(if ($env:TRYTON_PORT) { [int]$env:TRYTON_PORT } else { 8000 }),
    [string]$PgHost = $env:PG_HOST,
    [Nullable[int]]$PgPort = $(if ($env:PG_PORT) { [int]$env:PG_PORT } else { $null }),
    [string]$PgUser = $(if ($env:PG_USER) { $env:PG_USER } else { "tryton" }),
    [string]$PgDb = $(if ($env:PG_DB) { $env:PG_DB } else { "tryton" }),
    [string]$PgPassword = $env:PG_PASSWORD,
    [string]$TrytonAdminEmail = $env:TRYTON_ADMIN_EMAIL,
    [string]$TrytonAdminPassword = $env:TRYTON_ADMIN_PASSWORD,
    [string]$TrytonLang = $env:TRYTON_LANG,
    [string]$TrytonExtraModules = $env:TRYTON_EXTRA_MODULES,
    [string]$FlutterDir = $env:FLUTTER_DIR,
    [string]$WindowsNodeDir = $(if ($env:WINDOWS_NODE_DIR) { $env:WINDOWS_NODE_DIR } else { Join-Path $env:LOCALAPPDATA "Programs\nodejs" }),
    # Official docs.flutter.dev/install/manual recommended Windows directory: %USERPROFILE%\develop\flutter
    [string]$WindowsFlutterDir = $(if ($env:WINDOWS_FLUTTER_DIR) { $env:WINDOWS_FLUTTER_DIR } else { Join-Path $env:USERPROFILE "develop\flutter" }),
    [string]$RepoUrl = "https://raw.githubusercontent.com/castro-bot/tryton-wsl-installer/main/install.sh",
    [string]$LocalScript = $env:LOCAL_INSTALL_SCRIPT,
    [switch]$SkipNode,
    [switch]$SkipFlutter,
    [switch]$SkipApt,
    [switch]$DryRun,
    [switch]$StartServer
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Info([string]$Msg) { Write-Host "[INFO] $Msg" -ForegroundColor Cyan }
function Write-Ok([string]$Msg)   { Write-Host "[ OK ] $Msg" -ForegroundColor Green }
function Write-Warn([string]$Msg) { Write-Host "[WARN] $Msg" -ForegroundColor Yellow }
function Write-Err([string]$Msg)  { Write-Host "[ERR ] $Msg" -ForegroundColor Red }

function Get-WslExePath {
    $modern = Join-Path $env:ProgramFiles "WSL\wsl.exe"
    if (Test-Path -LiteralPath $modern) {
        return $modern
    }
    $cmd = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }
    return $null
}

function Invoke-WslCapture([string[]]$Arguments) {
    $wslExe = Get-WslExePath
    # PowerShell 5.1 throws NativeCommandError on stderr redirects when ErrorActionPreference=Stop.
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $output = (& $wslExe @Arguments 2>&1)
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevPref
    }
    $lines = @($output | ForEach-Object { ("$_" -replace "`0", "").TrimEnd() })
    return [PSCustomObject]@{
        ExitCode = $exitCode
        Lines    = $lines
        Text     = ($lines -join "`n").Trim()
    }
}

function Invoke-WslStream([string[]]$Arguments, [string]$StdinText = $null) {
    $wslExe = Get-WslExePath
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        if ($null -ne $StdinText) {
            $StdinText | & $wslExe @Arguments | Out-Host
        } else {
            & $wslExe @Arguments | Out-Host
        }
        return [int]$LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevPref
    }
}

function Install-WslViaDismAndMsi {
    $rebootRequired = $false

    Write-Info "Enabling required Windows features (Microsoft-Windows-Subsystem-Linux & VirtualMachinePlatform)..."
    foreach ($feature in @("Microsoft-Windows-Subsystem-Linux", "VirtualMachinePlatform")) {
        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & dism.exe /online /enable-feature "/featurename:$feature" /all /norestart | Out-Host
            $dismExit = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevPref
        }
        if ($dismExit -eq 3010) {
            $rebootRequired = $true
        } elseif ($dismExit -ne 0) {
            Write-Err "dism.exe failed enabling '$feature' (exit code $dismExit)."
            return [PSCustomObject]@{ Success = $false; RebootRequired = $false; ExitCode = $dismExit }
        }
    }

    # Download and silently install the latest official Microsoft WSL MSI from GitHub
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
    Write-Info "Downloading latest official Microsoft WSL ($arch) installer from GitHub..."

    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/microsoft/WSL/releases/latest" -Headers @{ "User-Agent" = "tryton-wsl-installer" }
    $asset = $release.assets | Where-Object { $_.name -match "^wsl\..*\.$arch\.msi$" } | Select-Object -First 1
    if (-not $asset -or $asset.browser_download_url -notmatch '^https://github\.com/microsoft/WSL/releases/download/') {
        Write-Err "Could not locate official Microsoft WSL .$arch.msi release asset."
        return [PSCustomObject]@{ Success = $false; RebootRequired = $rebootRequired; ExitCode = 1 }
    }

    $msiPath = Join-Path $env:TEMP $asset.name
    try {
        $prevProgress = $ProgressPreference
        $ProgressPreference = "SilentlyContinue"
        try {
            Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $msiPath -UseBasicParsing
        } finally {
            $ProgressPreference = $prevProgress
        }

        $sig = Get-AuthenticodeSignature -FilePath $msiPath
        if ($sig.Status -ne "Valid" -or -not $sig.SignerCertificate -or $sig.SignerCertificate.Subject -notlike "*Microsoft*") {
            Write-Err "Downloaded WSL MSI failed Microsoft Authenticode signature verification ($($sig.Status))."
            return [PSCustomObject]@{ Success = $false; RebootRequired = $rebootRequired; ExitCode = 1 }
        }

        Write-Info "Installing $($asset.name)..."
        $proc = Start-Process -FilePath "msiexec.exe" -ArgumentList @("/i", "`"$msiPath`"", "/qn", "/norestart") -Wait -PassThru
        if ($proc.ExitCode -eq 3010) {
            $rebootRequired = $true
        } elseif ($proc.ExitCode -ne 0) {
            Write-Err "WSL MSI installation failed (exit code $($proc.ExitCode))."
            return [PSCustomObject]@{ Success = $false; RebootRequired = $rebootRequired; ExitCode = $proc.ExitCode }
        }
    } finally {
        if (Test-Path -LiteralPath $msiPath) {
            Remove-Item -LiteralPath $msiPath -Force -ErrorAction SilentlyContinue
        }
    }

    return [PSCustomObject]@{ Success = $true; RebootRequired = $rebootRequired; ExitCode = 0 }
}

function Invoke-ElevatedWslBootstrap {
    # Launches an elevated PowerShell via standard Windows UAC (-Verb RunAs) ONLY for enabling WSL.
    $tempScript = Join-Path $env:TEMP ("tryton-wsl-enable-" + [guid]::NewGuid().ToString("N") + ".ps1")
    $elevBody = @'
$ErrorActionPreference = "Continue"
$rebootRequired = $false
Write-Host "[INFO] Enabling Windows Subsystem for Linux..." -ForegroundColor Cyan
& wsl.exe --install --no-distribution
$wslExit = $LASTEXITCODE
if ($wslExit -eq 3010) {
    $rebootRequired = $true
} elseif ($wslExit -ne 0) {
    Write-Host "[INFO] Enabling WSL features via DISM + official Microsoft WSL MSI..." -ForegroundColor Cyan
    foreach ($feature in @("Microsoft-Windows-Subsystem-Linux", "VirtualMachinePlatform")) {
        & dism.exe /online /enable-feature "/featurename:$feature" /all /norestart
        if ($LASTEXITCODE -eq 3010) {
            $rebootRequired = $true
        } elseif ($LASTEXITCODE -ne 0) {
            exit $LASTEXITCODE
        }
    }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/microsoft/WSL/releases/latest" -Headers @{ "User-Agent" = "tryton-wsl-installer" }
    $asset = $release.assets | Where-Object { $_.name -match "^wsl\..*\.$arch\.msi$" } | Select-Object -First 1
    if (-not $asset -or $asset.browser_download_url -notmatch '^https://github\.com/microsoft/WSL/releases/download/') {
        exit 1
    }
    $msiPath = Join-Path $env:TEMP $asset.name
    try {
        $ProgressPreference = "SilentlyContinue"
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $msiPath -UseBasicParsing
        $sig = Get-AuthenticodeSignature -FilePath $msiPath
        if ($sig.Status -ne "Valid" -or -not $sig.SignerCertificate -or $sig.SignerCertificate.Subject -notlike "*Microsoft*") {
            exit 1
        }
        $p = Start-Process -FilePath "msiexec.exe" -ArgumentList @("/i", "`"$msiPath`"", "/qn", "/norestart") -Wait -PassThru
        if ($p.ExitCode -eq 3010) {
            $rebootRequired = $true
        } elseif ($p.ExitCode -ne 0) {
            exit $p.ExitCode
        }
    } finally {
        if (Test-Path -LiteralPath $msiPath) { Remove-Item -LiteralPath $msiPath -Force -ErrorAction SilentlyContinue }
    }
}
if ($rebootRequired) { exit 3010 }
exit 0
'@
    try {
        Set-Content -LiteralPath $tempScript -Value $elevBody -Encoding UTF8
        Write-Info "Requesting Administrator approval (Windows UAC prompt) to install WSL..."
        try {
            $proc = Start-Process -FilePath "powershell.exe" `
                -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$tempScript`"") `
                -Verb RunAs -Wait -PassThru
        } catch {
            Write-Err "Administrator elevation was cancelled or denied."
            return [PSCustomObject]@{ Success = $false; RebootRequired = $false; ExitCode = 1 }
        }
        if ($proc.ExitCode -eq 3010) {
            return [PSCustomObject]@{ Success = $true; RebootRequired = $true; ExitCode = 0 }
        }
        if ($proc.ExitCode -ne 0) {
            Write-Err "Elevated WSL installation failed (exit code $($proc.ExitCode))."
            return [PSCustomObject]@{ Success = $false; RebootRequired = $false; ExitCode = $proc.ExitCode }
        }
        return [PSCustomObject]@{ Success = $true; RebootRequired = $false; ExitCode = 0 }
    } finally {
        if (Test-Path -LiteralPath $tempScript) {
            Remove-Item -LiteralPath $tempScript -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-IsAdministrator {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-InstalledWslDistros {
    $res = Invoke-WslCapture @("--list", "--quiet")
    if ($res.ExitCode -ne 0) {
        return @()
    }
    return @($res.Lines | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
}

function Get-OnlineWslDistros {
    $res = Invoke-WslCapture @("--list", "--online")
    if ($res.ExitCode -ne 0) {
        return @()
    }
    $names = @()
    $inTable = $false
    foreach ($line in $res.Lines) {
        $clean = $line.Trim()
        # Match localized ALL-CAPS table headers (e.g. "NAME  FRIENDLY NAME" or "NOMBRE  NOMBRE DESCRIPTIVO")
        if (-not $inTable -and $clean -cmatch '^[A-Z\p{Lu}]{3,}\s{2,}[A-Z\p{Lu}]') {
            $inTable = $true
            continue
        }
        if ($inTable -and $clean -match '^([A-Za-z0-9._-]+)\s+') {
            $names += $Matches[1]
        }
    }
    return $names
}

function Resolve-LinuxUsername([string]$Requested) {
    $candidate = $Requested
    if (-not $candidate -and $env:USERNAME) {
        $candidate = $env:USERNAME.ToLowerInvariant() -replace '[^a-z0-9_-]', ''
    }
    if (-not $candidate -or $candidate -eq "root" -or $candidate -notmatch '^[a-z_][a-z0-9_-]{0,31}$') {
        $candidate = "tryton"
    }
    return $candidate
}

function Add-WindowsUserPath([string]$Dir) {
    $normalized = $Dir.TrimEnd('\')
    $currentUserPath = [Environment]::GetEnvironmentVariable("Path", "User")
    $existing = @()
    if ($currentUserPath) {
        $existing = @($currentUserPath -split ';' | Where-Object { $_ -and $_.Trim() -ne "" })
    }
    $alreadyInUser = $false
    foreach ($entry in $existing) {
        if ($entry.TrimEnd('\') -ieq $normalized) {
            $alreadyInUser = $true
            break
        }
    }
    if (-not $alreadyInUser) {
        $newPath = (@($existing) + @($normalized)) -join ';'
        [Environment]::SetEnvironmentVariable("Path", $newPath, "User")
    }

    $sessionParts = @($env:PATH -split ';' | Where-Object { $_ -and $_.Trim() -ne "" })
    $alreadyInSession = $false
    foreach ($entry in $sessionParts) {
        if ($entry.TrimEnd('\') -ieq $normalized) {
            $alreadyInSession = $true
            break
        }
    }
    if (-not $alreadyInSession) {
        $env:PATH = "$normalized;$env:PATH"
    }
}

function Expand-ZipSafe([string]$ZipPath, [string]$DestDir) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (-not (Test-Path -LiteralPath $DestDir)) {
        New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
    }
    $destFull = [IO.Path]::GetFullPath($DestDir)
    if (-not $destFull.EndsWith('\')) {
        $destFull += '\'
    }

    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $zip.Entries) {
            $targetPath = [IO.Path]::GetFullPath((Join-Path $destFull $entry.FullName))
            if (-not $targetPath.StartsWith($destFull, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Refusing to extract zip entry outside destination directory: $($entry.FullName)"
            }
            if ($entry.FullName.EndsWith('/') -or $entry.FullName.EndsWith('\') -or [string]::IsNullOrEmpty($entry.Name)) {
                if (-not (Test-Path -LiteralPath $targetPath)) {
                    New-Item -ItemType Directory -Path $targetPath -Force | Out-Null
                }
            } else {
                $parent = [IO.Path]::GetDirectoryName($targetPath)
                if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $targetPath, $true)
            }
        }
    } finally {
        $zip.Dispose()
    }
}

function Invoke-NativeQuiet([string]$Exe, [string[]]$Arguments) {
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = (& $Exe @Arguments 2>&1)
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevPref
    }
    return [PSCustomObject]@{
        ExitCode = $code
        Text     = ((@($out) | ForEach-Object { "$_" }) -join "`n").Trim()
    }
}

function Install-WindowsNodeJs([bool]$IsDryRun) {
    $existingNode = Get-Command node.exe -ErrorAction SilentlyContinue
    if (-not $existingNode) {
        foreach ($candidateDir in @(
            (Join-Path $env:ProgramFiles "nodejs"),
            $WindowsNodeDir
        )) {
            $localNode = Join-Path $candidateDir "node.exe"
            if (Test-Path -LiteralPath $localNode) {
                Add-WindowsUserPath $candidateDir
                $existingNode = Get-Command $localNode -ErrorAction SilentlyContinue
                break
            }
        }
    }
    if ($existingNode) {
        $verRes = Invoke-NativeQuiet $existingNode.Source @("-v")
        Write-Ok "Node.js $($verRes.Text) is already installed on Windows ($($existingNode.Source))."
        return 0
    }

    # Preferred official Windows method from nodejs.org/en/download: winget OpenJS.NodeJS.LTS
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($winget) {
        if ($IsDryRun) {
            Write-Info "[DRY-RUN] Would install Windows Node.js LTS via winget (OpenJS.NodeJS.LTS)."
            return 0
        }

        Write-Info "Installing Node.js LTS on Windows via winget (OpenJS.NodeJS.LTS)..."
        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & $winget.Source install --id OpenJS.NodeJS.LTS --exact --silent --accept-package-agreements --accept-source-agreements | Out-Host
            $wingetExit = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevPref
        }

        if ($wingetExit -eq 0) {
            foreach ($candidateDir in @(
                (Join-Path $env:ProgramFiles "nodejs"),
                $WindowsNodeDir
            )) {
                $installedNode = Join-Path $candidateDir "node.exe"
                if (Test-Path -LiteralPath $installedNode) {
                    Add-WindowsUserPath $candidateDir
                    $vNode = Invoke-NativeQuiet $installedNode @("-v")
                    Write-Ok "Installed Node.js $($vNode.Text) on Windows via winget ($candidateDir)."
                    return 0
                }
            }
            Write-Ok "Installed OpenJS.NodeJS.LTS on Windows via winget."
            return 0
        }
        Write-Warn "winget OpenJS.NodeJS.LTS returned exit code $wingetExit; falling back to official nodejs.org/dist archive..."
    }

    # Fallback: official nodejs.org/dist portable zip with SHA-256 verification
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
    Write-Info "Resolving latest Node.js LTS release for Windows ($arch)..."

    $index = Invoke-RestMethod -Uri "https://nodejs.org/dist/index.json" -Headers @{ "User-Agent" = "tryton-wsl-installer" }
    $lts = @($index | Where-Object { $_.lts }) | Select-Object -First 1
    if (-not $lts -or $lts.version -notmatch '^v\d+\.\d+\.\d+$') {
        Write-Err "Could not resolve latest Node.js LTS version."
        return 1
    }

    $nodeVer = $lts.version
    $archiveName = "node-$nodeVer-win-$arch.zip"
    $nodeUrl = "https://nodejs.org/dist/$nodeVer/$archiveName"
    $shasumsUrl = "https://nodejs.org/dist/$nodeVer/SHASUMS256.txt"

    if ($IsDryRun) {
        Write-Info "[DRY-RUN] Would install Windows Node.js LTS $nodeVer from $nodeUrl into $WindowsNodeDir and add to User PATH."
        return 0
    }

    $tmpZip = Join-Path $env:TEMP ("tryton-" + $archiveName)
    $stageDir = Join-Path $env:TEMP ("tryton-node-stage-" + [guid]::NewGuid().ToString("N"))
    try {
        Write-Info "Downloading Windows Node.js LTS $nodeVer ($arch)..."
        $prevProgress = $ProgressPreference
        $ProgressPreference = "SilentlyContinue"
        try {
            Invoke-WebRequest -Uri $nodeUrl -OutFile $tmpZip -UseBasicParsing
            $shasumsText = Invoke-RestMethod -Uri $shasumsUrl -Headers @{ "User-Agent" = "tryton-wsl-installer" }
        } finally {
            $ProgressPreference = $prevProgress
        }

        $expectedSha = $null
        foreach ($line in ($shasumsText -split "`r?`n")) {
            if ($line -match ("^([0-9a-fA-F]{64})\s+" + [regex]::Escape($archiveName) + "$")) {
                $expectedSha = $Matches[1].ToLowerInvariant()
                break
            }
        }
        $actualSha = (Get-FileHash -LiteralPath $tmpZip -Algorithm SHA256).Hash.ToLowerInvariant()
        if (-not $expectedSha -or $actualSha -ne $expectedSha) {
            Write-Err "SHA-256 verification failed for Windows $archiveName."
            return 1
        }

        Write-Info "Extracting Node.js LTS $nodeVer to $WindowsNodeDir..."
        Expand-ZipSafe $tmpZip $stageDir
        $innerDir = Join-Path $stageDir ("node-$nodeVer-win-$arch")
        if (-not (Test-Path -LiteralPath $innerDir)) {
            Write-Err "Unexpected Node.js zip layout (missing $innerDir)."
            return 1
        }

        $parentDir = Split-Path -Parent $WindowsNodeDir
        if ($parentDir -and -not (Test-Path -LiteralPath $parentDir)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }
        if (Test-Path -LiteralPath $WindowsNodeDir) {
            Remove-Item -LiteralPath $WindowsNodeDir -Recurse -Force
        }
        Move-Item -LiteralPath $innerDir -Destination $WindowsNodeDir

        Add-WindowsUserPath $WindowsNodeDir
        $vNode = Invoke-NativeQuiet (Join-Path $WindowsNodeDir "node.exe") @("-v")
        $vNpm  = Invoke-NativeQuiet (Join-Path $WindowsNodeDir "npm.cmd") @("-v")
        Write-Ok "Installed Node.js $($vNode.Text) and npm $($vNpm.Text) on Windows ($WindowsNodeDir)."
        return 0
    } finally {
        if (Test-Path -LiteralPath $tmpZip)   { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Ensure-WindowsGit([bool]$IsDryRun) {
    $gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($gitCmd) {
        return $gitCmd.Source
    }
    foreach ($candidate in @(
        (Join-Path $env:ProgramFiles "Git\cmd\git.exe"),
        (Join-Path $env:LOCALAPPDATA "Programs\Git\cmd\git.exe")
    )) {
        if (Test-Path -LiteralPath $candidate) {
            Add-WindowsUserPath (Split-Path -Parent $candidate)
            return $candidate
        }
    }

    if ($IsDryRun) {
        Write-Info "[DRY-RUN] Git for Windows not found; would attempt winget install Git.Git (required by Flutter on Windows)."
        return $null
    }

    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($winget) {
        Write-Info "Installing Git for Windows via winget (required by Flutter on Windows)..."
        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & $winget.Source install --id Git.Git --exact --silent --accept-package-agreements --accept-source-agreements | Out-Host
        } finally {
            $ErrorActionPreference = $prevPref
        }
        foreach ($candidate in @(
            (Join-Path $env:ProgramFiles "Git\cmd\git.exe"),
            (Join-Path $env:LOCALAPPDATA "Programs\Git\cmd\git.exe")
        )) {
            if (Test-Path -LiteralPath $candidate) {
                Add-WindowsUserPath (Split-Path -Parent $candidate)
                return $candidate
            }
        }
    }

    Write-Warn "Git for Windows was not found. Flutter on Windows requires Git (https://git-scm.com/download/win)."
    return $null
}

function Install-VsCodeFlutterExtension([bool]$IsDryRun) {
    $codeCmd = Get-Command code.cmd -ErrorAction SilentlyContinue
    if (-not $codeCmd) {
        foreach ($candidate in @(
            (Join-Path $env:LOCALAPPDATA "Programs\Microsoft VS Code\bin\code.cmd"),
            (Join-Path $env:ProgramFiles "Microsoft VS Code\bin\code.cmd")
        )) {
            if (Test-Path -LiteralPath $candidate) {
                $codeCmd = Get-Command $candidate -ErrorAction SilentlyContinue
                break
            }
        }
    }
    if (-not $codeCmd) {
        return
    }

    if ($IsDryRun) {
        Write-Info "[DRY-RUN] VS Code detected ($($codeCmd.Source)); would install extension 'Dart-Code.flutter'."
        return
    }

    Write-Info "VS Code detected; installing official Flutter extension (Dart-Code.flutter)..."
    $extRes = Invoke-NativeQuiet $codeCmd.Source @("--install-extension", "Dart-Code.flutter", "--force")
    if ($extRes.ExitCode -eq 0) {
        Write-Ok "Installed VS Code extension 'Dart-Code.flutter'."
    } else {
        Write-Warn "Could not install VS Code extension 'Dart-Code.flutter' automatically (exit code $($extRes.ExitCode))."
    }
}

function Install-WindowsFlutter([bool]$IsDryRun) {
    $existingFlutter = Get-Command flutter.bat -ErrorAction SilentlyContinue
    if (-not $existingFlutter) {
        $localFlutter = Join-Path $WindowsFlutterDir "bin\flutter.bat"
        if (Test-Path -LiteralPath $localFlutter) {
            Add-WindowsUserPath (Join-Path $WindowsFlutterDir "bin")
            $existingFlutter = Get-Command $localFlutter -ErrorAction SilentlyContinue
        }
    }
    if ($existingFlutter) {
        Write-Ok "Flutter SDK is already installed on Windows ($($existingFlutter.Source))."
        Install-VsCodeFlutterExtension $IsDryRun
        return 0
    }

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Write-Info "Resolving latest Flutter stable release for Windows..."
    $manifest = Invoke-RestMethod -Uri "https://storage.googleapis.com/flutter_infra_release/releases/releases_windows.json" -Headers @{ "User-Agent" = "tryton-wsl-installer" }
    $stableHash = $manifest.current_release.stable
    $rel = @($manifest.releases | Where-Object { $_.hash -eq $stableHash }) | Select-Object -First 1
    if (-not $rel -or -not $rel.archive) {
        Write-Err "Could not resolve latest Flutter stable Windows release."
        return 1
    }

    $flutterVer = $rel.version
    $flutterUrl = "$($manifest.base_url)/$($rel.archive)"
    $expectedSha = if ($rel.sha256) { $rel.sha256.ToLowerInvariant() } else { $null }
    if ($flutterUrl -notmatch '^https://storage\.googleapis\.com/flutter_infra_release/') {
        Write-Err "Unexpected Flutter download URL: $flutterUrl"
        return 1
    }

    if ($IsDryRun) {
        Write-Info "[DRY-RUN] Would install Windows Flutter $flutterVer from $flutterUrl into $WindowsFlutterDir and add bin to User PATH."
        Install-VsCodeFlutterExtension $true
        return 0
    }

    $gitExe = Ensure-WindowsGit $false

    $tmpZip = Join-Path $env:TEMP ("tryton-flutter-$flutterVer.zip")
    $stageDir = Join-Path $env:TEMP ("tryton-flutter-stage-" + [guid]::NewGuid().ToString("N"))
    try {
        Write-Info "Downloading Flutter $flutterVer for Windows (this may take a few minutes)..."
        $prevProgress = $ProgressPreference
        $ProgressPreference = "SilentlyContinue"
        try {
            Invoke-WebRequest -Uri $flutterUrl -OutFile $tmpZip -UseBasicParsing
        } finally {
            $ProgressPreference = $prevProgress
        }

        if ($expectedSha) {
            $actualSha = (Get-FileHash -LiteralPath $tmpZip -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actualSha -ne $expectedSha) {
                Write-Err "SHA-256 verification failed for Windows Flutter $flutterVer archive."
                return 1
            }
        }

        Write-Info "Extracting Flutter $flutterVer to $WindowsFlutterDir..."
        Expand-ZipSafe $tmpZip $stageDir
        $innerDir = Join-Path $stageDir "flutter"
        if (-not (Test-Path -LiteralPath $innerDir)) {
            Write-Err "Unexpected Flutter zip layout (missing $innerDir)."
            return 1
        }

        $parentDir = Split-Path -Parent $WindowsFlutterDir
        if ($parentDir -and -not (Test-Path -LiteralPath $parentDir)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }
        if (Test-Path -LiteralPath $WindowsFlutterDir) {
            Remove-Item -LiteralPath $WindowsFlutterDir -Recurse -Force
        }
        Move-Item -LiteralPath $innerDir -Destination $WindowsFlutterDir

        $flutterBinDir = Join-Path $WindowsFlutterDir "bin"
        Add-WindowsUserPath $flutterBinDir

        if ($gitExe) {
            $safeDirPath = $WindowsFlutterDir -replace '\\', '/'
            [void](Invoke-NativeQuiet $gitExe @("config", "--global", "--add", "safe.directory", $safeDirPath))
        }

        $flutterBat = Join-Path $flutterBinDir "flutter.bat"
        if ($gitExe -and (Test-Path -LiteralPath $flutterBat)) {
            [void](Invoke-NativeQuiet $flutterBat @("--suppress-analytics", "config", "--no-analytics"))
            [void](Invoke-NativeQuiet $flutterBat @("--suppress-analytics", "--version"))
        }

        Write-Ok "Installed Flutter $flutterVer on Windows ($WindowsFlutterDir)."
        Install-VsCodeFlutterExtension $false
        return 0
    } finally {
        if (Test-Path -LiteralPath $tmpZip)   { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-TrytonWslMain {
    $isDryRun = ($DryRun -or $env:DRY_RUN -eq "1")
    $installNode = (-not $SkipNode -and $env:INSTALL_NODE -ne "0")
    $installFlutter = (-not $SkipFlutter -and $env:INSTALL_FLUTTER -ne "0")

    # 1. Validate inputs before touching WSL
    if ($BaseDistro -notmatch '^[a-zA-Z0-9._-]+$') {
        Write-Err "Invalid BaseDistro '$BaseDistro'."
        return 1
    }
    if ($Distro -and $Distro -notmatch '^[a-zA-Z0-9._-]+$') {
        Write-Err "Invalid Distro '$Distro'."
        return 1
    }
    if ($LinuxUser -and ($LinuxUser -eq "root" -or $LinuxUser -notmatch '^[a-z_][a-z0-9_-]{0,31}$')) {
        Write-Err "Invalid LinuxUser '$LinuxUser'. Use a lowercase Linux username (not root)."
        return 1
    }
    if ($TrytonSeries -ne "latest" -and $TrytonSeries -notmatch '^\d+\.\d+$') {
        Write-Err "Invalid TrytonSeries '$TrytonSeries'. Expected 'latest' or 'X.Y' (e.g. 7.2)."
        return 1
    }
    if ($TrytonPort -lt 1024 -or $TrytonPort -gt 65535) {
        Write-Err "Invalid TrytonPort '$TrytonPort'. Must be between 1024 and 65535."
        return 1
    }
    if ($null -ne $PgPort -and ($PgPort -lt 1 -or $PgPort -gt 65535)) {
        Write-Err "Invalid PgPort '$PgPort'. Must be between 1 and 65535."
        return 1
    }
    if ($PgUser -notmatch '^[a-z_][a-z0-9_]{0,62}$') {
        Write-Err "Invalid PgUser '$PgUser'."
        return 1
    }
    if ($PgDb -notmatch '^[a-z_][a-z0-9_]{0,62}$') {
        Write-Err "Invalid PgDb '$PgDb'."
        return 1
    }
    if ($PgHost -and $PgHost -notmatch '^[a-zA-Z0-9._:-]+$') {
        Write-Err "Invalid PgHost '$PgHost'."
        return 1
    }
    if ($PgHost -and -not $PgPassword) {
        Write-Err "PgPassword is required when PgHost is specified."
        return 1
    }

    # 2. Verify WSL is installed (and auto-install it on clean Windows machines)
    if (-not (Get-WslExePath)) {
        Write-Err "wsl.exe was not found on this Windows machine (requires Windows 10 2004+ or Windows 11)."
        return 1
    }

    # Clean Windows ships a stub System32\wsl.exe; `wsl.exe --status` returns non-zero until WSL is installed.
    $status = Invoke-WslCapture @("--status")
    if ($status.ExitCode -ne 0) {
        Write-Warn "Windows Subsystem for Linux (WSL) is not installed yet on this machine."
        if ($isDryRun) {
            Write-Info "[DRY-RUN] Would install WSL (via wsl.exe --install --no-distribution or DISM + official Microsoft WSL MSI)."
            return 0
        }

        $rebootNeeded = $false
        if (-not (Test-IsAdministrator)) {
            $elev = Invoke-ElevatedWslBootstrap
            if (-not $elev.Success) {
                return $elev.ExitCode
            }
            if ($elev.RebootRequired) {
                $rebootNeeded = $true
            }
        } else {
            Write-Info "Installing WSL automatically..."
            $installExit = Invoke-WslStream @("--install", "--no-distribution")
            if ($installExit -eq 3010) {
                $rebootNeeded = $true
            } elseif ($installExit -ne 0) {
                # Older Windows inbox wsl.exe stubs reject --no-distribution; fall back to DISM + official Microsoft WSL MSI.
                Write-Warn "Inbox wsl.exe stub did not accept --no-distribution; installing WSL via DISM + official Microsoft WSL MSI..."
                $fallback = Install-WslViaDismAndMsi
                if (-not $fallback.Success) {
                    return $fallback.ExitCode
                }
                if ($fallback.RebootRequired) {
                    $rebootNeeded = $true
                }
            }
        }

        $after = Invoke-WslCapture @("--status")
        if ($rebootNeeded -or $after.ExitCode -ne 0) {
            Write-Ok "WSL has been installed!"
            Write-Warn "Windows requires a reboot to finish enabling WSL2."
            Write-Host "Please reboot Windows, then re-run this exact same command to install $BaseDistro and Tryton." -ForegroundColor Yellow
            return 0
        }

        Write-Ok "WSL is installed and ready!"
    }

    $installedDistros = @(Get-InstalledWslDistros)
    $targetDistro = $Distro
    $provisionedNewDistro = $false
    $effectiveLinuxUser = $null

    if (-not $targetDistro) {
        if ($installedDistros.Count -gt 0) {
            $targetDistro = $installedDistros[0]
            Write-Info "Using existing default WSL distro: $targetDistro"
        } else {
            $targetDistro = $BaseDistro
        }
    }

    # 3. Auto-install target distro if it is not installed yet
    if ($installedDistros -notcontains $targetDistro) {
        $onlineDistros = @(Get-OnlineWslDistros)
        $imageToInstall = $BaseDistro
        if ($onlineDistros -contains $targetDistro -and -not $env:WSL_BASE_DISTRO -and -not $PSBoundParameters.ContainsKey('BaseDistro')) {
            $imageToInstall = $targetDistro
        }

        if ($isDryRun) {
            if ($targetDistro -ne $imageToInstall) {
                Write-Info "[DRY-RUN] Would run: wsl.exe --install $imageToInstall --name $targetDistro --no-launch"
            } else {
                Write-Info "[DRY-RUN] Would run: wsl.exe --install $imageToInstall --no-launch"
            }
            Write-Info "[DRY-RUN] Would bootstrap Linux user '$(Resolve-LinuxUsername $LinuxUser)' and run install.sh (Tryton + Node.js + Flutter in WSL)."
            if ($installNode)    { [void](Install-WindowsNodeJs $true) }
            if ($installFlutter) { [void](Install-WindowsFlutter $true) }
            return 0
        }

        $installArgs = @("--install", $imageToInstall, "--no-launch")
        if ($targetDistro -ne $imageToInstall) {
            $installArgs = @("--install", $imageToInstall, "--name", $targetDistro, "--no-launch")
        }

        Write-Info "WSL distro '$targetDistro' not found. Installing '$imageToInstall' (non-interactive)..."
        $distroExit = Invoke-WslStream $installArgs
        if ($distroExit -ne 0 -and $distroExit -ne 3010) {
            Write-Err "Failed to install WSL distro '$imageToInstall' (exit code $distroExit)."
            Write-Warn "If Windows just enabled WSL for the first time, reboot Windows and re-run this exact same command."
            return $distroExit
        }

        $installedAfter = @(Get-InstalledWslDistros)
        if ($installedAfter -notcontains $targetDistro) {
            Write-Warn "WSL installed '$targetDistro', but a Windows reboot is required before it can start. Reboot and re-run this command."
            return 0
        }

        $provisionedNewDistro = $true
        $effectiveLinuxUser = Resolve-LinuxUsername $LinuxUser
        Write-Info "Bootstrapping non-root Linux user '$effectiveLinuxUser' inside '$targetDistro'..."

        $bootstrapScript = @'
set -euo pipefail
TARGET_USER="$1"
if ! id -u "$TARGET_USER" >/dev/null 2>&1; then
    useradd -m -s /bin/bash -G sudo "$TARGET_USER"
fi
mkdir -p /etc/sudoers.d
printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$TARGET_USER" > "/etc/sudoers.d/$TARGET_USER"
chmod 440 "/etc/sudoers.d/$TARGET_USER"
if command -v visudo >/dev/null 2>&1; then
    visudo -cf "/etc/sudoers.d/$TARGET_USER" >/dev/null
fi
cat > /etc/wsl.conf <<EOF
[user]
default=$TARGET_USER

[boot]
systemd=true
EOF
'@ -replace "`r`n", "`n"

        $bootB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($bootstrapScript))
        $bootExit = Invoke-WslStream @("-d", $targetDistro, "-u", "root", "--", "bash", "-c", 'base64 -di | bash -s -- "$1"', "_", $effectiveLinuxUser) $bootB64
        if ($bootExit -ne 0) {
            Write-Err "Failed to bootstrap Linux user '$effectiveLinuxUser' in '$targetDistro' (exit code $bootExit)."
            return $bootExit
        }

        # Terminate once so /etc/wsl.conf default user & systemd take effect cleanly
        [void](Invoke-WslCapture @("--terminate", $targetDistro))
        Write-Ok "WSL distro '$targetDistro' is ready (default user: $effectiveLinuxUser)."
    } else {
        Write-Info "Using existing WSL distro: $targetDistro"
    }

    # 4. Build environment arguments passed safely to WSL `env`
    $envArgs = @(
        "TRYTON_SERIES=$TrytonSeries",
        "TRYTON_PORT=$TrytonPort",
        "PG_USER=$PgUser",
        "PG_DB=$PgDb"
    )
    if ($null -ne $PgPort)    { $envArgs += "PG_PORT=$PgPort" }
    if ($InstallDir)          { $envArgs += "INSTALL_DIR=$InstallDir" }
    if ($DataDir)             { $envArgs += "DATA_DIR=$DataDir" }
    if ($PgHost)              { $envArgs += "PG_HOST=$PgHost" }
    if ($PgPassword)          { $envArgs += "PG_PASSWORD=$PgPassword" }
    if ($TrytonAdminEmail)    { $envArgs += "TRYTON_ADMIN_EMAIL=$TrytonAdminEmail" }
    if ($TrytonAdminPassword) { $envArgs += "TRYTON_ADMIN_PASSWORD=$TrytonAdminPassword" }
    if ($TrytonLang)          { $envArgs += "TRYTON_LANG=$TrytonLang" }
    if ($TrytonExtraModules)  { $envArgs += "TRYTON_EXTRA_MODULES=$TrytonExtraModules" }
    if ($FlutterDir)          { $envArgs += "FLUTTER_DIR=$FlutterDir" }
    $envArgs += ("INSTALL_NODE=" + $(if ($installNode) { "1" } else { "0" }))
    $envArgs += ("INSTALL_FLUTTER=" + $(if ($installFlutter) { "1" } else { "0" }))
    if ($SkipApt -or $env:SKIP_APT -eq "1") { $envArgs += "SKIP_APT=1" }
    if ($isDryRun)                          { $envArgs += "DRY_RUN=1" }

    $wslPrefix = @("-d", $targetDistro)
    if ($effectiveLinuxUser) {
        $wslPrefix += @("-u", $effectiveLinuxUser)
    }

    # 5. Obtain install.sh content (from local file for testing, or over HTTPS from GitHub)
    if ($LocalScript) {
        if (-not (Test-Path -LiteralPath $LocalScript)) {
            Write-Err "LocalScript not found: $LocalScript"
            return 1
        }
        Write-Info "Running local installer script inside '$targetDistro': $LocalScript"
        $scriptContent = (Get-Content -LiteralPath $LocalScript -Raw) -replace "`r`n", "`n"
    } else {
        if ($RepoUrl -notmatch '^https://') {
            Write-Err "RepoUrl must use HTTPS."
            return 1
        }
        Write-Info "Downloading installer from $RepoUrl..."
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $scriptContent = (Invoke-RestMethod -Uri $RepoUrl) -replace "`r`n", "`n"
    }

    # 6. Execute install.sh inside WSL via base64 -di (immune to PowerShell CR/encoding mangling)
    $scriptB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($scriptContent))
    $wslArgs = $wslPrefix + @("--", "env") + $envArgs + @("bash", "-c", "base64 -di | bash -s")
    $runExit = Invoke-WslStream $wslArgs $scriptB64
    if ($runExit -ne 0) {
        Write-Err "Tryton installation inside WSL distro '$targetDistro' failed (exit code $runExit)."
        return $runExit
    }

    Write-Ok "Tryton (+ WSL Node.js & Flutter) installation finished in WSL distro '$targetDistro'!"

    # 7. Install Node.js LTS & Flutter SDK natively on Windows as well
    if ($installNode) {
        $winNodeExit = Install-WindowsNodeJs $isDryRun
        if ($winNodeExit -ne 0) {
            return $winNodeExit
        }
    }
    if ($installFlutter) {
        $winFlutterExit = Install-WindowsFlutter $isDryRun
        if ($winFlutterExit -ne 0) {
            return $winFlutterExit
        }
    }

    Write-Host ""
    Write-Ok "All installations finished (WSL + Windows)!"
    Write-Host "  View credentials:  wsl -d $targetDistro -- cat ~/tryton/.credentials" -ForegroundColor Gray
    Write-Host "  Start Tryton:      wsl -d $targetDistro -- ~/tryton/start.sh" -ForegroundColor Gray
    if ($installNode -or $installFlutter) {
        Write-Host "  Windows Node/Flutter: open a new PowerShell window and run 'node -v' and 'flutter --version'" -ForegroundColor Gray
    }
    if ($provisionedNewDistro) {
        Write-Host "  Remove test distro later:  wsl --unregister $targetDistro" -ForegroundColor Gray
    }

    if ($StartServer -and -not $isDryRun) {
        $targetDir = if ($InstallDir) { $InstallDir } else { '$HOME/tryton' }
        Write-Info "Starting Tryton server in '$targetDistro' (open http://localhost:$TrytonPort in your browser)..."
        $startArgs = $wslPrefix + @("--", "bash", "-lc", "exec `"$targetDir/start.sh`"")
        return (Invoke-WslStream $startArgs)
    }

    return 0
}

$__exitCode = Invoke-TrytonWslMain
if ($PSCommandPath) {
    exit $__exitCode
}
