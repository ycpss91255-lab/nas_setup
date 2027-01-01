#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
IMAGE="nas-setup-test:26.04"
docker build -q -t "$IMAGE" test >/dev/null
WORK="$(mktemp -d "$PWD/radius/client/test/.work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
as_me=(--user "$(id -u):$(id -g)")
docker info -f '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless && as_me=()
docker run --rm --network none "${as_me[@]}" -v "$PWD:/repo:ro" -v "$WORK:/kit" "$IMAGE" \
    bash /repo/radius/client/build-kit.sh --ssid LabWiFi --ca /repo/radius/client/test/fixtures/test-ca.pem --out /kit >/dev/null
docker run --rm -e WIFI_KIT=/kit/Windows -v "$PWD/radius/client:/client:ro" -v "$WORK:/kit:ro" mcr.microsoft.com/powershell:latest pwsh -NoProfile -Command '
$ErrorActionPreference = "Stop"
Set-PSRepository PSGallery -InstallationPolicy Trusted
Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser -Force | Out-Null
Import-Module Pester -MinimumVersion 5.5
$c = New-PesterConfiguration
$c.Run.Path = "/client/test/windows.Tests.ps1"
$c.Run.Exit = $true
$c.Output.Verbosity = "Detailed"
Invoke-Pester -Configuration $c
'
