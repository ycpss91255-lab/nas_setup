[CmdletBinding(PositionalBinding = $false)]
param(
    [switch]$Remove,
    [ValidateSet('Auto', 'WPA3ENT', 'WPA2')]
    [string]$Security = 'WPA2',
    [switch]$NoConnect,
    [Parameter(ValueFromRemainingArguments)]
    [string[]]$Rest
)

$Lang = if ((Get-UICulture).Name -like 'zh*') { 'zh' } else { 'en' }
if ($Rest) {
    if ($Rest.Count -ne 2 -or $Rest[0] -ne '--lang' -or $Rest[1] -notin 'en', 'zh') { throw 'Usage: wifi-setup-windows.ps1 [-Remove] [-Security Auto|WPA3ENT|WPA2] [-NoConnect] [--lang en|zh]' }
    $Lang = $Rest[1]
}
function Get-Text([string]$En, [string]$Zh) { if ($Lang -eq 'zh') { $Zh } else { $En } }

$Ssid = '__WIFI_SSID__'
$ServerName = '__WIFI_SERVER_NAME__'
$OuterId = 'anonymous'
$CaSha1 = '__WIFI_CA_SHA1__'
$CaSha256 = '__WIFI_CA_SHA256_DER__'
$CaPem = @'
__WIFI_CA_PEM__
'@

function Get-LabCa {
    param([string]$Pem = $CaPem)
    $b64 = ($Pem -replace '-----(BEGIN|END) CERTIFICATE-----', '') -replace '\s', ''
    $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String($b64))
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $h256 = [System.BitConverter]::ToString($sha.ComputeHash($cert.RawData)).Replace('-', '')
    if ($cert.Thumbprint -ne $CaSha1 -or $h256 -ne $CaSha256) {
        throw (Get-Text 'The CA certificate fingerprint is wrong. The script may have been changed. Download it again' 'CA 憑證的指紋不對，腳本可能被改過，請重新下載')
    }
    $cert
}

function Assert-LabWindows {
    param([int]$Build)
    if ($Build -lt 22000) { throw (Get-Text 'This script supports only Windows 11' '這個腳本只支援 Windows 11') }
}

function Select-LabAuthentication {
    param([string]$DriverText)
    if ($DriverText -match 'WPA3\s*-\s*(Enterprise|企業)\s+CCMP') { 'WPA3ENT' } else { 'WPA2' }
}

function New-WlanProfileXml {
    param([ValidateSet('WPA3ENT', 'WPA2')][string]$Authentication)
    $hash = ($CaSha1 -split '(..)' | Where-Object { $_ }) -join ' '
@"
<?xml version="1.0"?>
<WLANProfile xmlns="http://www.microsoft.com/networking/WLAN/profile/v1">
  <name>$Ssid</name>
  <SSIDConfig>
    <SSID>
      <name>$Ssid</name>
    </SSID>
    <nonBroadcast>true</nonBroadcast>
  </SSIDConfig>
  <connectionType>ESS</connectionType>
  <connectionMode>auto</connectionMode>
  <MSM>
    <security>
      <authEncryption>
        <authentication>$Authentication</authentication>
        <encryption>AES</encryption>
        <useOneX>true</useOneX>
      </authEncryption>
      <OneX xmlns="http://www.microsoft.com/networking/OneX/v1">
        <cacheUserData>true</cacheUserData>
        <authMode>user</authMode>
        <EAPConfig>
          <EapHostConfig xmlns="http://www.microsoft.com/provisioning/EapHostConfig">
            <EapMethod>
              <Type xmlns="http://www.microsoft.com/provisioning/EapCommon">21</Type>
              <VendorId xmlns="http://www.microsoft.com/provisioning/EapCommon">0</VendorId>
              <VendorType xmlns="http://www.microsoft.com/provisioning/EapCommon">0</VendorType>
              <AuthorId xmlns="http://www.microsoft.com/provisioning/EapCommon">311</AuthorId>
            </EapMethod>
            <Config xmlns="http://www.microsoft.com/provisioning/EapHostConfig">
              <EapTtls xmlns="http://www.microsoft.com/provisioning/EapTtlsConnectionPropertiesV1">
                <ServerValidation>
                  <ServerNames>$ServerName</ServerNames>
                  <TrustedRootCAHash>$hash</TrustedRootCAHash>
                  <DisablePrompt>true</DisablePrompt>
                </ServerValidation>
                <Phase2Authentication>
                  <PAPAuthentication />
                </Phase2Authentication>
                <Phase1Identity>
                  <IdentityPrivacy>true</IdentityPrivacy>
                  <AnonymousIdentity>$OuterId</AnonymousIdentity>
                </Phase1Identity>
              </EapTtls>
            </Config>
          </EapHostConfig>
        </EAPConfig>
      </OneX>
    </security>
  </MSM>
  <MacRandomization xmlns="http://www.microsoft.com/networking/WLAN/profile/v3">
    <enableRandomization>false</enableRandomization>
  </MacRandomization>
</WLANProfile>
"@
}

function Get-LabAdapter {
    $found = @(Get-NetAdapter -Physical | Where-Object PhysicalMediaType -match '802\.11' | Where-Object {
        try { (Get-PnpDeviceProperty -InstanceId $_.PnPDeviceID -KeyName 'DEVPKEY_Device_InLocalMachineContainer' -ErrorAction Stop).Data -eq $true } catch { $false }
    })
    if ($found.Count -eq 1) { $found[0].Name }
}

function Install-LabProfile {
    param([string[]]$Order, [string]$Dir, [string]$Interface)
    $backup = Join-Path $Dir 'backup'
    New-Item -ItemType Directory -Force -Path $backup | Out-Null
    netsh wlan export profile name="$Ssid" folder="$backup" interface="$Interface" | Out-Null
    $saved = @(Get-ChildItem -Path $backup -Filter '*.xml')
    $xml = Join-Path $Dir 'lab-wifi.xml'
    foreach ($a in $Order) {
        [IO.File]::WriteAllText($xml, (New-WlanProfileXml -Authentication $a), [Text.UTF8Encoding]::new($false))
        netsh wlan delete profile name="$Ssid" interface="$Interface" | Out-Null
        netsh wlan add profile filename="$xml" interface="$Interface" user=current | Out-Host
        if ($LASTEXITCODE -eq 0) { return $a }
    }
    netsh wlan delete profile name="$Ssid" interface="$Interface" | Out-Null
    foreach ($f in $saved) { netsh wlan add profile filename="$($f.FullName)" interface="$Interface" user=current | Out-Null }
    $null
}

if ($MyInvocation.InvocationName -eq '.') { return }

$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw (Get-Text 'This script runs only on Windows' '這個腳本只能在 Windows 執行') }
Assert-LabWindows -Build ([Environment]::OSVersion.Version.Build)

$store = [System.Security.Cryptography.X509Certificates.X509Store]::new('Root', 'CurrentUser')

if ($Remove) {
    netsh wlan delete profile name="$Ssid" | Out-Null
    $store.Open('ReadWrite')
    $store.Certificates | Where-Object Thumbprint -eq $CaSha1 | ForEach-Object { $store.Remove($_) }
    $store.Close()
    Write-Host (Get-Text "Removed the $Ssid profile and CA" "已刪除 $Ssid 的設定和 CA")
    exit 0
}

$interface = Get-LabAdapter
if (!$interface) {
    Write-Host (Get-Text 'Contact the lab administrator.' '請聯絡管理員。')
    exit 1
}
$cert = Get-LabCa
$store.Open('ReadWrite')
if (-not ($store.Certificates | Where-Object Thumbprint -eq $CaSha1)) {
    Write-Host (Get-Text 'Installing the CA certificate: when the security warning appears, check that the thumbprint is __WIFI_CA_SHA1_GROUPED__ and then click Yes' '安裝 CA 憑證：跳出安全性警告時，確認指紋是 __WIFI_CA_SHA1_GROUPED__ 再按「是」')
    try { $store.Add($cert) } catch { $store.Close(); throw (Get-Text 'The CA certificate was not installed (did you click No on the security warning?). The Wi-Fi profile was not added' '沒有安裝 CA 憑證(安全性警告按了「否」?),沒有加入 Wi-Fi 設定') }
}
$installed = [bool]($store.Certificates | Where-Object Thumbprint -eq $CaSha1)
$store.Close()
if (-not $installed) { throw (Get-Text 'The CA certificate was not installed' '沒有安裝 CA 憑證') }

$auth = $Security
if ($auth -eq 'Auto') {
    $auth = Select-LabAuthentication -DriverText (netsh wlan show drivers | Out-String)
}

$order = @($auth)
if ($auth -eq 'WPA3ENT' -and $Security -eq 'Auto') { $order += 'WPA2' }
$work = Join-Path ([IO.Path]::GetTempPath()) ("$Ssid-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $work | Out-Null
try {
    $auth = Install-LabProfile -Order $order -Dir $work -Interface $interface
} finally {
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $work
}
if (-not $auth) { throw (Get-Text 'Could not add the Wi-Fi profile. The previous profile with the same name was restored' '加入 Wi-Fi 設定失敗，原本同名的設定已放回') }
Write-Host (Get-Text "Added the $Ssid profile ($auth)" "已加入 $Ssid 的設定 ($auth)")

if ($NoConnect) { exit 0 }
netsh wlan connect name="$Ssid" interface="$interface" | Out-Host
if ($LASTEXITCODE -ne 0) {
    Write-Host (Get-Text "The profile was saved. When $Ssid is in range, select $Ssid in the Wi-Fi list at the lower right to connect" "設定已寫入；請在 $Ssid 訊號範圍內，從右下角 Wi-Fi 清單點 $Ssid 連線")
} else {
    Write-Host (Get-Text "When the sign-in window appears, enter your LDAP account and password. If it does not appear, select $Ssid in the Wi-Fi list at the lower right" "跳出登入視窗時，輸入自己的 LDAP 帳號密碼。沒有跳出時，從右下角 Wi-Fi 清單點 $Ssid 連線")
}
exit 0
