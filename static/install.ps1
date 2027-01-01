<#
.SYNOPSIS
  AA4C CLI Official Installer for Windows x86_64 (PowerShell 5.1+ / PowerShell 7+).

.DESCRIPTION
  - Verifies OpenSSH Ed25519 signed manifest + expiry + archive & binary SHA-256.
  - Multi-origin fallback (https://dl.aa4c.com -> GitHub Releases) with HTTP 206 resume.
  - Supports offline archive verification (--Offline), dry-run preflight, JSON output,
    atomic same-volume replacement with rollback on -Upgrade.
  - Never modifies system PATH, starts a background daemon, creates an identity DB,
    or edits MCP client configuration files.
#>
[CmdletBinding()]
param(
    [ValidateSet('preview', 'stable')]
    [string]$Channel = 'preview',
    [string]$Version = '',
    [ValidateSet('auto', 'dl', 'github')]
    [string]$Source = 'auto',
    [string[]]$Mirror = @(),
    [string]$Dest = '',
    [string]$Offline = '',
    [string]$Manifest = '',
    [string]$ManifestSig = '',
    [string]$Sha256 = '',
    [string]$AllowedSigners = '',
    [switch]$Upgrade,
    [switch]$DryRun,
    [switch]$Json,
    [switch]$AllowExpired,
    [switch]$SkipExecVerify
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Trusted AA4C release signing key (must stay byte-identical with keys/release-signing.pub)
$DEFAULT_ALLOWED_SIGNERS = 'release@aa4c.com namespaces="aa4c-release-manifest,aa4c-release-channel,aa4c-installer" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBTI4E79QGnzY9dYdzMKwwJVRtQh2wZJwONZPDvKTbAy'
$SIGNER_IDENTITY = 'release@aa4c.com'
$MANIFEST_NAMESPACE = 'aa4c-release-manifest'
$CHANNEL_NAMESPACE = 'aa4c-release-channel'
$DEFAULT_CDN_ORIGIN = 'https://dl.aa4c.com'
$DEFAULT_GITHUB_REPO = 'AA4C-ORG/AA4C'

# Exit codes (identical to install.sh)
$EXIT_OK = 0
$EXIT_USAGE = 2
$EXIT_MISSING_TOOL = 10
$EXIT_NETWORK = 11
$EXIT_UNSUPPORTED_PLATFORM = 12
$EXIT_CONFLICT = 14
$EXIT_SIGNATURE = 21
$EXIT_CHECKSUM = 22
$EXIT_EXPIRED = 23
$EXIT_MANIFEST_INVALID = 24
$EXIT_VERIFY_FAILED = 25
$EXIT_IO_ERROR = 26

$script:WorkDir = ''
$script:Target = 'x86_64-pc-windows-msvc'
$script:ResolvedVersion = ''
$script:ResolvedChannel = ''
$script:SelectedSource = ''
$script:FinalDest = ''
$script:ArchiveSha = ''
$script:BinarySha = ''
$script:VerifiedSig = $false
$script:AlreadyInstalled = $false

function Write-Log([string]$Message) {
    [Console]::Error.WriteLine("[aa4c-install] $Message")
}

function Redact-Url([string]$Url) {
    $u = $Url -replace '^(https?://)[^/@]+@', '$1***@'
    return ($u -replace '\?.*$', '')
}

function Exit-Result([int]$ExitCode, [string]$Status, [string]$Code, [string]$Message) {
    if ($script:WorkDir -and (Test-Path -LiteralPath $script:WorkDir)) {
        Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($Json) {
        $obj = [ordered]@{
            status             = $Status
            code               = $Code
            exit_code          = $ExitCode
            message            = $Message
            version            = $script:ResolvedVersion
            channel            = $script:ResolvedChannel
            target             = $script:Target
            source             = $script:SelectedSource
            install_path       = $script:FinalDest
            archive_sha256     = $script:ArchiveSha
            binary_sha256      = $script:BinarySha
            verified_signature = $script:VerifiedSig
            already_installed  = $script:AlreadyInstalled
            dry_run            = [bool]$DryRun
        }
        Write-Output ($obj | ConvertTo-Json -Compress)
    } else {
        if ($ExitCode -eq 0) {
            Write-Output $Message
        } else {
            [Console]::Error.WriteLine("ERROR [$Code]: $Message")
        }
    }
    exit $ExitCode
}

function Get-FileSha256([string]$Path) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Find-SshKeygen {
    $sysPath = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh-keygen.exe'
    if (Test-Path -LiteralPath $sysPath) { return $sysPath }
    $cmd = Get-Command ssh-keygen -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    Exit-Result $EXIT_MISSING_TOOL 'error' 'missing_tool' 'OpenSSH ssh-keygen.exe is required for Ed25519 signature verification (built into Windows 10 1809+ / Windows 11)'
}

function Verify-SshSignature([string]$DataFile, [string]$SigFile, [string]$Namespace, [string]$SignersPath, [string]$Label) {
    if (-not (Test-Path -LiteralPath $DataFile) -or -not (Test-Path -LiteralPath $SigFile)) {
        Exit-Result $EXIT_SIGNATURE 'error' 'signature_invalid' "Missing data or signature file for $Label"
    }
    $keygen = Find-SshKeygen
    # Use file-handle redirection (Start-Process -RedirectStandardInput) instead of .NET anonymous
    # pipe writes, which can hang on Windows built-in OpenSSH_for_Windows_9.5p2.
    $outFile = Join-Path $script:WorkDir ("kg-out-" + [guid]::NewGuid().ToString('N') + '.txt')
    $errFile = Join-Path $script:WorkDir ("kg-err-" + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        $argList = @(
            '-Y', 'verify',
            '-f', "`"$SignersPath`"",
            '-I', "`"$SIGNER_IDENTITY`"",
            '-n', "`"$Namespace`"",
            '-s', "`"$SigFile`""
        )
        $proc = Start-Process -FilePath $keygen `
            -ArgumentList $argList `
            -RedirectStandardInput $DataFile `
            -RedirectStandardOutput $outFile `
            -RedirectStandardError $errFile `
            -NoNewWindow -Wait -PassThru
        if ($proc.ExitCode -ne 0) {
            $stderr = ''
            if (Test-Path -LiteralPath $errFile) {
                $stderr = (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue)
            }
            Exit-Result $EXIT_SIGNATURE 'error' 'signature_invalid' "OpenSSH Ed25519 signature verification failed for $Label ($($stderr.Trim()))"
        }
    } finally {
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}

function Assert-NotExpired([long]$ExpiresEpoch, [string]$Label) {
    if ($ExpiresEpoch -le 0) {
        Exit-Result $EXIT_MANIFEST_INVALID 'error' 'manifest_invalid' "$Label is missing expires_epoch"
    }
    if ($AllowExpired) {
        Write-Log "Skipping expiry check for $Label (-AllowExpired)"
        return
    }
    $nowEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($nowEpoch -gt $ExpiresEpoch) {
        Exit-Result $EXIT_EXPIRED 'error' 'manifest_expired' "$Label expired (expires_epoch=$ExpiresEpoch, now=$nowEpoch)"
    }
}

function Assert-AllowedUrl([string]$Url) {
    if ($Url -match '^https://') { return }
    if ($Url -match '^http://(127\.0\.0\.1|localhost|\[::1\]):') { return }
    Exit-Result $EXIT_USAGE 'error' 'usage_error' "Refusing non-HTTPS URL: $(Redact-Url $Url)"
}

function Fetch-SmallFile([string]$Url, [string]$OutFile) {
    Assert-AllowedUrl $Url
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $tmp = "$OutFile.tmp"
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        try {
            Invoke-WebRequest -Uri $Url -OutFile $tmp -UseBasicParsing -TimeoutSec 30 | Out-Null
            Move-Item -LiteralPath $tmp -Destination $OutFile -Force
            return $true
        } catch {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            if ($attempt -lt 3) { Start-Sleep -Seconds 1 }
        }
    }
    return $false
}

function Download-WithResumeOneOrigin([string]$Url, [string]$PartFile, [long]$ExpectedSize) {
    Assert-AllowedUrl $Url
    Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $true
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(300)
    try {
        for ($attempt = 1; $attempt -le 4; $attempt++) {
            [long]$offset = 0
            if (Test-Path -LiteralPath $PartFile) {
                $offset = (Get-Item -LiteralPath $PartFile).Length
            }
            if ($offset -gt $ExpectedSize) {
                Write-Log "Partial file exceeded expected size; restarting clean"
                Remove-Item -LiteralPath $PartFile -Force -ErrorAction SilentlyContinue
                $offset = 0
            } elseif ($offset -eq $ExpectedSize -and $ExpectedSize -gt 0) {
                return $true
            }

            try {
                $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $Url)
                if ($offset -gt 0) {
                    Write-Log "Resuming $(Redact-Url $Url) from byte $offset/$ExpectedSize (attempt $attempt/4)"
                    $req.Headers.Range = New-Object System.Net.Http.Headers.RangeHeaderValue($offset, $null)
                } else {
                    Write-Log "Downloading $(Redact-Url $Url) ($ExpectedSize bytes, attempt $attempt/4)"
                }

                $resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                try {
                    $code = [int]$resp.StatusCode
                    if ($offset -gt 0 -and $code -eq 206) {
                        $cr = $resp.Content.Headers.ContentRange
                        if ($null -eq $cr -or $cr.From -ne $offset -or $cr.Length -ne $ExpectedSize) {
                            Write-Log "Content-Range mismatch; resetting partial file"
                            Remove-Item -LiteralPath $PartFile -Force -ErrorAction SilentlyContinue
                            continue
                        }
                        $inStream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
                        $outStream = [System.IO.File]::Open($PartFile, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write)
                        try {
                            $inStream.CopyTo($outStream)
                        } finally {
                            $outStream.Dispose()
                            $inStream.Dispose()
                        }
                    } elseif ($code -eq 200) {
                        if ($offset -gt 0) {
                            Write-Log "Origin returned HTTP 200 instead of 206; rewriting from byte 0"
                        }
                        $inStream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
                        $outStream = [System.IO.File]::Open($PartFile, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
                        try {
                            $inStream.CopyTo($outStream)
                        } finally {
                            $outStream.Dispose()
                            $inStream.Dispose()
                        }
                    } elseif ($code -eq 416) {
                        Remove-Item -LiteralPath $PartFile -Force -ErrorAction SilentlyContinue
                        continue
                    } else {
                        Write-Log "HTTP $code from $(Redact-Url $Url)"
                        if ($attempt -lt 4) { Start-Sleep -Seconds 1 }
                        continue
                    }
                } finally {
                    $resp.Dispose()
                    $req.Dispose()
                }

                if ((Test-Path -LiteralPath $PartFile) -and ((Get-Item -LiteralPath $PartFile).Length -eq $ExpectedSize)) {
                    return $true
                }
            } catch {
                Write-Log "Transfer interrupted on attempt ${attempt}: $($_.Exception.Message)"
                if ($attempt -lt 4) { Start-Sleep -Seconds 1 }
            }
        }
    } finally {
        $client.Dispose()
        $handler.Dispose()
    }
    return $false
}

function Check-ExistingInstall([string]$ExpectedBinSha) {
    $existingCmd = Get-Command aa4c -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $script:FinalDest) {
        if ($ExpectedBinSha) {
            $curSha = Get-FileSha256 $script:FinalDest
            if ($curSha -eq $ExpectedBinSha) {
                $script:AlreadyInstalled = $true
                $script:BinarySha = $curSha
                Exit-Result $EXIT_OK 'ok' 'already_installed' "AA4C $($script:ResolvedVersion) ($($script:Target)) is already installed and verified at $($script:FinalDest)"
            }
        }
        if (-not $Upgrade) {
            Exit-Result $EXIT_CONFLICT 'error' 'already_installed_conflict' "Existing aa4c.exe found at $($script:FinalDest); re-run with -Upgrade to replace with automatic rollback"
        }
    } elseif ($existingCmd -and $existingCmd.Source -ne $script:FinalDest) {
        if ($ExpectedBinSha -and (Test-Path -LiteralPath $existingCmd.Source)) {
            $curSha = Get-FileSha256 $existingCmd.Source
            if ($curSha -eq $ExpectedBinSha) {
                $script:AlreadyInstalled = $true
                $script:FinalDest = $existingCmd.Source
                $script:BinarySha = $curSha
                Exit-Result $EXIT_OK 'ok' 'already_installed' "AA4C $($script:ResolvedVersion) ($($script:Target)) is already installed and verified at $($existingCmd.Source)"
            }
        }
        if (-not $Upgrade) {
            Exit-Result $EXIT_CONFLICT 'error' 'already_installed_conflict' "Another aa4c exists in PATH at $($existingCmd.Source); inspect it first or pass -Upgrade / -Dest explicitly"
        }
    }
}

# 1. Platform & parameter validation
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
if ($env:OS -ne 'Windows_NT') {
    Exit-Result $EXIT_UNSUPPORTED_PLATFORM 'error' 'unsupported_platform' 'install.ps1 only supports Windows x86_64'
}
$osArch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
if ($osArch -ne 'X64') {
    Exit-Result $EXIT_UNSUPPORTED_PLATFORM 'error' 'unsupported_platform' "Unsupported Windows CPU architecture '$osArch'; only x86_64 (X64) is supported"
}
if ($Version -and $Version -notmatch '^v\d+\.\d+\.\d+') {
    Exit-Result $EXIT_USAGE 'error' 'usage_error' "Invalid -Version format: $Version (expected e.g. v0.0.8)"
}
if ($Mirror -and $Mirror.Count -gt 0) {
    $cleanMirrors = @()
    foreach ($m in $Mirror) {
        $u = $m.TrimEnd('/')
        Assert-AllowedUrl $u
        $cleanMirrors += $u
    }
    $Mirror = $cleanMirrors
}
if ($Sha256) {
    $Sha256 = $Sha256.ToLowerInvariant()
    if ($Sha256 -notmatch '^[0-9a-f]{64}$') {
        Exit-Result $EXIT_USAGE 'error' 'usage_error' 'Invalid -Sha256 digest (must be 64 hex chars)'
    }
}
if (-not $Dest) {
    $Dest = Join-Path $env:LOCALAPPDATA 'Programs\AA4C\bin'
}
$script:FinalDest = Join-Path $Dest 'aa4c.exe'

# 2. Same-volume staging directory
if ($DryRun) {
    $script:WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ("aa4c-install-" + [guid]::NewGuid().ToString('N'))
} else {
    [System.IO.Directory]::CreateDirectory($Dest) | Out-Null
    $script:WorkDir = Join-Path $Dest (".aa4c-install-" + [guid]::NewGuid().ToString('N'))
}
New-Item -ItemType Directory -Path $script:WorkDir -Force | Out-Null

# Prepare allowed_signers file
if ($AllowedSigners) {
    if (-not (Test-Path -LiteralPath $AllowedSigners)) {
        Exit-Result $EXIT_USAGE 'error' 'usage_error' "-AllowedSigners file not found: $AllowedSigners"
    }
    $signersPath = $AllowedSigners
} else {
    $signersPath = Join-Path $script:WorkDir 'allowed_signers'
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($signersPath, "$DEFAULT_ALLOWED_SIGNERS`n", $utf8NoBom)
}

$archivePath = ''
$extractMember = ''
$expectedArchiveSha = ''
[long]$expectedArchiveSize = 0
$expectedBinSha = ''

if ($Offline) {
    # ---------------- OFFLINE MODE ----------------
    if (-not (Test-Path -LiteralPath $Offline)) {
        Exit-Result $EXIT_IO_ERROR 'error' 'install_io_error' "Offline archive not found: $Offline"
    }
    $script:SelectedSource = 'offline'
    $archivePath = $Offline
    $baseName = [System.IO.Path]::GetFileName($Offline)

    if ($Manifest) {
        if (-not $ManifestSig) {
            Exit-Result $EXIT_USAGE 'error' 'usage_error' '-Manifest requires -ManifestSig for cryptographic verification'
        }
        Verify-SshSignature $Manifest $ManifestSig $MANIFEST_NAMESPACE $signersPath 'offline manifest.json'
        $script:VerifiedSig = $true
        $mDoc = Get-Content -LiteralPath $Manifest -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:ResolvedVersion = [string]$mDoc.tag
        $script:ResolvedChannel = [string]$mDoc.channel
        Assert-NotExpired ([long]$mDoc.expires_epoch) 'offline manifest.json'
        $tEntry = $mDoc.targets | Where-Object { $_.target -eq $script:Target } | Select-Object -First 1
        if (-not $tEntry) {
            Exit-Result $EXIT_MANIFEST_INVALID 'error' 'manifest_invalid' "Manifest missing target $($script:Target)"
        }
        if ($baseName -eq $tEntry.cli.name) {
            $expectedArchiveSize = [long]$tEntry.cli.size
            $expectedArchiveSha = [string]$tEntry.cli.sha256
            $extractMember = [string]$tEntry.cli.binary_path
            $expectedBinSha = [string]$tEntry.cli.binary_sha256
        } elseif ($baseName -eq $tEntry.bundle.name) {
            $expectedArchiveSize = [long]$tEntry.bundle.size
            $expectedArchiveSha = [string]$tEntry.bundle.sha256
            $extractMember = [string]$tEntry.bundle.cli_path
            $expectedBinSha = [string]$tEntry.bundle.cli_sha256
        } else {
            Exit-Result $EXIT_MANIFEST_INVALID 'error' 'manifest_invalid' "Offline archive '$baseName' does not match signed manifest for $($script:Target)"
        }
    } elseif ($Sha256) {
        $expectedArchiveSha = $Sha256
        if ($baseName -match '^(aa4c(?:-cli)?-(v[^-]+)-x86_64-pc-windows-msvc)\.zip$') {
            $extractMember = "$($Matches[1])/aa4c.exe"
            $script:ResolvedVersion = $Matches[2]
            $script:ResolvedChannel = $Channel
        } else {
            Exit-Result $EXIT_UNSUPPORTED_PLATFORM 'error' 'unsupported_platform' "Offline archive name '$baseName' does not match target $($script:Target)"
        }
    } else {
        Exit-Result $EXIT_USAGE 'error' 'usage_error' '-Offline requires (-Manifest + -ManifestSig) or -Sha256'
    }

    Check-ExistingInstall $expectedBinSha

    $script:ArchiveSha = Get-FileSha256 $archivePath
    if ($script:ArchiveSha -ne $expectedArchiveSha) {
        Exit-Result $EXIT_CHECKSUM 'error' 'checksum_mismatch' "Offline archive SHA-256 mismatch (got $($script:ArchiveSha), expected $expectedArchiveSha)"
    }
    if ($expectedArchiveSize -gt 0 -and (Get-Item -LiteralPath $archivePath).Length -ne $expectedArchiveSize) {
        Exit-Result $EXIT_CHECKSUM 'error' 'checksum_mismatch' 'Offline archive size mismatch'
    }
} else {
    # ---------------- ONLINE MODE ----------------
    $origins = @()
    if ($Mirror -and $Mirror.Count -gt 0) {
        $origins = $Mirror
    } else {
        switch ($Source) {
            'auto'   { $origins = @($DEFAULT_CDN_ORIGIN, "https://github.com/$DEFAULT_GITHUB_REPO") }
            'dl'     { $origins = @($DEFAULT_CDN_ORIGIN) }
            'github' { $origins = @("https://github.com/$DEFAULT_GITHUB_REPO") }
        }
    }

    $manifestLocal = Join-Path $script:WorkDir 'manifest.json'
    $manifestSigLocal = Join-Path $script:WorkDir 'manifest.json.sig'
    $expectedManifestSha = ''

    if (-not $Version) {
        $chanLocal = Join-Path $script:WorkDir 'channel.json'
        $chanSigLocal = Join-Path $script:WorkDir 'channel.json.sig'
        $chanOk = $false
        foreach ($base in $origins) {
            if ($base -like 'https://github.com/*') { continue }
            $cUrl = "$base/channels/$Channel.json"
            $csUrl = "$base/channels/$Channel.json.sig"
            Write-Log "Fetching signed channel pointer from $(Redact-Url $cUrl)"
            if ((Fetch-SmallFile $cUrl $chanLocal) -and (Fetch-SmallFile $csUrl $chanSigLocal)) {
                $chanOk = $true
                break
            }
        }
        if (-not $chanOk) {
            Exit-Result $EXIT_NETWORK 'error' 'network_error' "Unable to fetch channel pointer for '$Channel'; pass -Version vX.Y.Z to pin an exact tag"
        }
        Verify-SshSignature $chanLocal $chanSigLocal $CHANNEL_NAMESPACE $signersPath "channels/$Channel.json"
        $cDoc = Get-Content -LiteralPath $chanLocal -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$cDoc.channel -ne $Channel) {
            Exit-Result $EXIT_MANIFEST_INVALID 'error' 'manifest_invalid' "Channel mismatch: requested '$Channel', signed pointer says '$($cDoc.channel)'"
        }
        Assert-NotExpired ([long]$cDoc.expires_epoch) "channels/$Channel.json"
        $Version = [string]$cDoc.tag
        $expectedManifestSha = [string]$cDoc.manifest_sha256
    }

    $manifestOk = $false
    foreach ($base in $origins) {
        if ($base -like 'https://github.com/*') {
            $mUrl = "$base/releases/download/$Version/manifest.json"
            $msUrl = "$base/releases/download/$Version/manifest.json.sig"
        } else {
            $mUrl = "$base/releases/$Version/manifest.json"
            $msUrl = "$base/releases/$Version/manifest.json.sig"
        }
        Write-Log "Fetching signed release manifest from $(Redact-Url $mUrl)"
        if ((Fetch-SmallFile $mUrl $manifestLocal) -and (Fetch-SmallFile $msUrl $manifestSigLocal)) {
            $manifestOk = $true
            break
        }
    }
    if (-not $manifestOk) {
        Exit-Result $EXIT_NETWORK 'error' 'network_error' "Failed to fetch manifest.json and manifest.json.sig for $Version from all origins"
    }

    Verify-SshSignature $manifestLocal $manifestSigLocal $MANIFEST_NAMESPACE $signersPath "releases/$Version/manifest.json"
    $script:VerifiedSig = $true

    if ($expectedManifestSha -and (Get-FileSha256 $manifestLocal) -ne $expectedManifestSha) {
        Exit-Result $EXIT_CHECKSUM 'error' 'checksum_mismatch' 'manifest.json SHA-256 does not match signed channel pointer'
    }

    $mDoc = Get-Content -LiteralPath $manifestLocal -Raw -Encoding UTF8 | ConvertFrom-Json
    $script:ResolvedVersion = [string]$mDoc.tag
    $script:ResolvedChannel = [string]$mDoc.channel
    if ($script:ResolvedVersion -ne $Version) {
        Exit-Result $EXIT_MANIFEST_INVALID 'error' 'manifest_invalid' "Signed manifest tag '$($script:ResolvedVersion)' does not match requested '$Version'"
    }
    Assert-NotExpired ([long]$mDoc.expires_epoch) "manifest.json ($Version)"

    $tEntry = $mDoc.targets | Where-Object { $_.target -eq $script:Target } | Select-Object -First 1
    if (-not $tEntry -or -not $tEntry.cli) {
        Exit-Result $EXIT_MANIFEST_INVALID 'error' 'manifest_invalid' "Manifest missing standalone CLI entry for $($script:Target)"
    }
    $cliName = [string]$tEntry.cli.name
    $expectedArchiveSize = [long]$tEntry.cli.size
    $expectedArchiveSha = [string]$tEntry.cli.sha256
    $extractMember = [string]$tEntry.cli.binary_path
    $expectedBinSha = [string]$tEntry.cli.binary_sha256

    Check-ExistingInstall $expectedBinSha

    if ($DryRun) {
        $script:ArchiveSha = $expectedArchiveSha
        $script:BinarySha = $expectedBinSha
        $script:SelectedSource = Redact-Url $origins[0]
        Exit-Result $EXIT_OK 'ok' 'dry_run_ok' "Preflight passed: $($script:ResolvedVersion) ($($script:ResolvedChannel)) for $($script:Target) -> $($script:FinalDest) (signature verified, no files written)"
    }

    $archivePath = Join-Path $script:WorkDir "$cliName.part"
    $dlOk = $false
    foreach ($base in $origins) {
        if ($base -like 'https://github.com/*') {
            $aUrl = "$base/releases/download/$($script:ResolvedVersion)/$cliName"
        } else {
            $aUrl = "$base/releases/$($script:ResolvedVersion)/$cliName"
        }
        if (Download-WithResumeOneOrigin $aUrl $archivePath $expectedArchiveSize) {
            $script:SelectedSource = Redact-Url $base
            $dlOk = $true
            break
        }
    }
    if (-not $dlOk) {
        Exit-Result $EXIT_NETWORK 'error' 'network_error' "Failed to download $cliName from all official origins after retries"
    }

    $script:ArchiveSha = Get-FileSha256 $archivePath
    if ($script:ArchiveSha -ne $expectedArchiveSha) {
        Exit-Result $EXIT_CHECKSUM 'error' 'checksum_mismatch' "Downloaded archive SHA-256 mismatch (got $($script:ArchiveSha), expected $expectedArchiveSha)"
    }
}

if ($DryRun) {
    $script:BinarySha = $expectedBinSha
    Exit-Result $EXIT_OK 'ok' 'dry_run_ok' "Offline preflight passed for $($script:ResolvedVersion) ($($script:Target)) -> $($script:FinalDest) (no files written)"
}

# 3. Single-entry ZIP extraction (prevents ZipSlip)
Add-Type -AssemblyName System.IO.Compression.FileSystem
$stagedBin = Join-Path $script:WorkDir 'aa4c.staged.exe'
try {
    $zip = [System.IO.Compression.ZipFile]::OpenRead($archivePath)
    try {
        $entry = $zip.GetEntry($extractMember)
        if (-not $entry) {
            $entry = $zip.GetEntry(($extractMember -replace '/', '\'))
        }
        if (-not $entry) {
            Exit-Result $EXIT_IO_ERROR 'error' 'install_io_error' "Expected CLI entry '$extractMember' not found in zip archive"
        }
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $stagedBin, $true)
    } finally {
        $zip.Dispose()
    }
} catch {
    Exit-Result $EXIT_IO_ERROR 'error' 'install_io_error' "Failed to extract CLI binary: $($_.Exception.Message)"
}

$script:BinarySha = Get-FileSha256 $stagedBin
if ($expectedBinSha -and $script:BinarySha -ne $expectedBinSha) {
    Exit-Result $EXIT_CHECKSUM 'error' 'checksum_mismatch' "Extracted binary SHA-256 mismatch (got $($script:BinarySha), expected $expectedBinSha)"
}

function Invoke-NativeQuiet([string]$ExePath, [string[]]$CliArgs) {
    $outFile = Join-Path $script:WorkDir ("chk-out-" + [guid]::NewGuid().ToString('N') + '.txt')
    $errFile = Join-Path $script:WorkDir ("chk-err-" + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        $proc = Start-Process -FilePath $ExePath `
            -ArgumentList $CliArgs `
            -RedirectStandardOutput $outFile `
            -RedirectStandardError $errFile `
            -NoNewWindow -Wait -PassThru
        return $proc.ExitCode
    } finally {
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}

# 4. Zero-side-effect self-check
if (-not $SkipExecVerify) {
    if ((Invoke-NativeQuiet $stagedBin @('version', '--json')) -ne 0) {
        Exit-Result $EXIT_VERIFY_FAILED 'error' 'verify_failed' "Staged aa4c.exe failed zero-side-effect 'version --json' check"
    }
    if ((Invoke-NativeQuiet $stagedBin @('commands', '--json')) -ne 0) {
        Exit-Result $EXIT_VERIFY_FAILED 'error' 'verify_failed' "Staged aa4c.exe failed zero-side-effect 'commands --json' check"
    }
}

# 5. Same-volume replacement with rollback on -Upgrade
if (Test-Path -LiteralPath $script:FinalDest) {
    if (-not $Upgrade) {
        Exit-Result $EXIT_CONFLICT 'error' 'already_installed_conflict' "Refusing to overwrite existing $($script:FinalDest) without -Upgrade"
    }
    $backup = Join-Path $Dest (".aa4c.rollback-" + [guid]::NewGuid().ToString('N') + '.exe')
    try {
        [System.IO.File]::Move($script:FinalDest, $backup)
        [System.IO.File]::Move($stagedBin, $script:FinalDest)
        if (-not $SkipExecVerify) {
            $docRc = Invoke-NativeQuiet $script:FinalDest @('doctor', '--json')
            if ($docRc -ne 0) { throw "doctor --json exited with $docRc" }
        }
        Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
    } catch {
        if (Test-Path -LiteralPath $backup) {
            Remove-Item -LiteralPath $script:FinalDest -Force -ErrorAction SilentlyContinue
            [System.IO.File]::Move($backup, $script:FinalDest)
        }
        Exit-Result $EXIT_VERIFY_FAILED 'error' 'verify_failed' "Upgrade failed and previous binary was restored: $($_.Exception.Message)"
    }
} else {
    try {
        [System.IO.File]::Move($stagedBin, $script:FinalDest)
        if (-not $SkipExecVerify) {
            $docRc = Invoke-NativeQuiet $script:FinalDest @('doctor', '--json')
            if ($docRc -ne 0) { throw "doctor --json exited with $docRc" }
        }
    } catch {
        Remove-Item -LiteralPath $script:FinalDest -Force -ErrorAction SilentlyContinue
        Exit-Result $EXIT_VERIFY_FAILED 'error' 'verify_failed' "Post-install verification failed; removed binary: $($_.Exception.Message)"
    }
}

Exit-Result $EXIT_OK 'ok' 'ok' "Installed AA4C CLI $($script:ResolvedVersion) ($($script:Target)) to $($script:FinalDest) (source: $($script:SelectedSource)). Run `"`"$($script:FinalDest)`" doctor --json`" to inspect environment; no daemon started and no MCP config modified."
