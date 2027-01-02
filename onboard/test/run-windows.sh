#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
docker run --rm -v "$PWD/onboard:/onboard:ro" mcr.microsoft.com/powershell:latest pwsh -NoProfile -Command '
$ErrorActionPreference = "Stop"
Set-PSRepository PSGallery -InstallationPolicy Trusted
Install-Module Pester -RequiredVersion 5.5.0 -Scope CurrentUser -Force
Import-Module Pester -RequiredVersion 5.5.0
$c = New-PesterConfiguration
$c.Run.Path = "/onboard/test/user-ssh-key.Tests.ps1"
$c.Run.Exit = $true
$c.Output.Verbosity = "Detailed"
Invoke-Pester -Configuration $c
'
