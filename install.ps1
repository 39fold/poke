# Keep variables and preferences local even when invoked with Invoke-Expression.
& {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = "Stop"

    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or
        [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [Runtime.InteropServices.Architecture]::X64) {
        throw "This installer requires Windows x86-64."
    }

    $binaryName = "poke-windows-x86_64.exe"
    $installDirectory = Join-Path $HOME ".local\bin"
    $installedPath = Join-Path $installDirectory "poke.exe"
    $releaseBaseUrl = "https://github.com/39fold/poke/releases/latest/download"

    # Keep the verified executable on the same volume for File.Replace.
    $temporaryDirectory = Join-Path $installDirectory (".poke-install-" + [Guid]::NewGuid())
    $binaryPath = Join-Path $temporaryDirectory $binaryName
    $checksumsPath = Join-Path $temporaryDirectory "SHA256SUMS"
    $previousProtocol = [Net.ServicePointManager]::SecurityProtocol
    [IO.Directory]::CreateDirectory($temporaryDirectory) | Out-Null
    try {
        [Net.ServicePointManager]::SecurityProtocol = $previousProtocol -bor [Net.SecurityProtocolType]::Tls12
        Write-Host "Installing Poke for windows-x86_64..."
        Invoke-WebRequest -UseBasicParsing -Uri "$releaseBaseUrl/SHA256SUMS" -OutFile $checksumsPath
        $asset = [Regex]::Escape($binaryName)
        $entries = @(Get-Content -LiteralPath $checksumsPath | Where-Object {
            $_ -cmatch "^\S+\s+\*?$asset(\s|$)"
        })
        if ($entries.Count -ne 1 -or $entries[0] -cnotmatch "^([0-9a-fA-F]{64})\s+\*?$asset\s*$") {
            throw "Expected one valid SHA256SUMS entry for $binaryName."
        }
        $expectedHash = $Matches[1]

        Invoke-WebRequest -UseBasicParsing -Uri "$releaseBaseUrl/$binaryName" -OutFile $binaryPath
        $actualHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $binaryPath).Hash
        if ($actualHash -ine $expectedHash) {
            throw "Checksum verification failed for $binaryName."
        }

        & $binaryPath --help *> $null
        if ($LASTEXITCODE -ne 0) {
            throw "The downloaded executable failed its smoke test."
        }
        if ([IO.Directory]::Exists($installedPath)) {
            throw "$installedPath is a directory."
        }
        if ([IO.File]::Exists($installedPath)) {
            # PowerShell converts $null to an empty string for a string parameter.
            [IO.File]::Replace($binaryPath, $installedPath, [System.Management.Automation.Language.NullString]::Value)
        }
        else {
            [IO.File]::Move($binaryPath, $installedPath)
        }
    }
    finally {
        [Net.ServicePointManager]::SecurityProtocol = $previousProtocol
        Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force
    }

    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if (($userPath -split ";") -notcontains $installDirectory) {
        $newUserPath = if ([String]::IsNullOrWhiteSpace($userPath)) {
            $installDirectory
        }
        else {
            "$userPath;$installDirectory"
        }
        [Environment]::SetEnvironmentVariable("Path", $newUserPath, "User")
    }

    if (($env:Path -split ";") -notcontains $installDirectory) {
        $env:Path = "$installDirectory;$env:Path"
    }

    Write-Host "Poke installed to $installedPath"
    Write-Host "Run 'poke --help' to get started."
}
