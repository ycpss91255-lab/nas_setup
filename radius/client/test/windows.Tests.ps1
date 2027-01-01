BeforeAll {
    $script:Dir = Join-Path $PSScriptRoot '..'
    $script:Kit = $env:WIFI_KIT
    $script:Ps1 = Join-Path $Kit 'scripts/wifi-setup-windows.ps1'
    $script:Tpl = Join-Path $Dir 'templates/wifi-setup-windows.ps1'
    $script:RepoPem = Get-Content -Raw (Join-Path $PSScriptRoot 'fixtures/test-ca.pem')
    . $Ps1
    $script:Cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new([System.Text.Encoding]::ASCII.GetBytes($RepoPem))
    function Get-Ns([xml]$x) {
        $ns = [System.Xml.XmlNamespaceManager]::new($x.NameTable)
        $ns.AddNamespace('w', 'http://www.microsoft.com/networking/WLAN/profile/v1')
        $ns.AddNamespace('o', 'http://www.microsoft.com/networking/OneX/v1')
        $ns.AddNamespace('h', 'http://www.microsoft.com/provisioning/EapHostConfig')
        $ns.AddNamespace('c', 'http://www.microsoft.com/provisioning/EapCommon')
        $ns.AddNamespace('t', 'http://www.microsoft.com/provisioning/EapTtlsConnectionPropertiesV1')
        ,$ns
    }
}

Describe 'wifi-setup-windows.ps1' {
    It '範本沒有註解，也沒有寫死 SSID 或 CA' {
        (Select-String -Path $Tpl -Pattern '^\s*#|\s#\s|<#' ) | Should -BeNullOrEmpty
        (Select-String -Path $Tpl -Pattern 'BEGIN CERTIFICATE') | Should -BeNullOrEmpty
        (Select-String -Path $Tpl -SimpleMatch "`$Ssid = '__WIFI_SSID__'") | Should -Not -BeNullOrEmpty
    }

    It '內嵌的 CA 是產生時給的 CA' {
        $CaPem.Trim() | Should -Be $RepoPem.Trim()
    }

    It 'SHA-1 和 SHA-256 指紋符合內嵌的 CA' {
        $Cert.Thumbprint | Should -Be $CaSha1
        [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::HashData($Cert.RawData)).Replace('-', '') | Should -Be $CaSha256
    }

    It 'CA 內容不對時 Get-LabCa 停止' {
        { Get-LabCa -Pem ($CaPem -replace '(?m)^MII', 'MIJ') } | Should -Throw
    }

    It 'Get-LabCa 回傳指紋正確的憑證' {
        (Get-LabCa).Thumbprint | Should -Be $CaSha1
    }

    It '<Auth> 的設定檔:SSID、未廣播也連線、Enterprise、AES、802.1X、TTLS + PAP、伺服器名稱、CA、匿名身分' -ForEach @(
        @{ Auth = 'WPA3ENT' }, @{ Auth = 'WPA2' }
    ) {
        [xml]$x = New-WlanProfileXml -Authentication $Auth
        $ns = Get-Ns $x
        $x.SelectSingleNode('/w:WLANProfile/w:name', $ns).InnerText | Should -Be 'LabWiFi'
        $x.SelectSingleNode('//w:SSIDConfig/w:SSID/w:name', $ns).InnerText | Should -Be 'LabWiFi'
        $x.SelectSingleNode('//w:SSIDConfig/w:nonBroadcast', $ns).InnerText | Should -Be 'true'
        $x.SelectSingleNode('//w:connectionType', $ns).InnerText | Should -Be 'ESS'
        $x.SelectSingleNode('//w:authEncryption/w:authentication', $ns).InnerText | Should -Be $Auth
        $x.SelectSingleNode('//w:authEncryption/w:encryption', $ns).InnerText | Should -Be 'AES'
        $x.SelectSingleNode('//w:authEncryption/w:useOneX', $ns).InnerText | Should -Be 'true'
        $x.SelectSingleNode('//o:OneX/o:authMode', $ns).InnerText | Should -Be 'user'
        $x.SelectSingleNode('//h:EapMethod/c:Type', $ns).InnerText | Should -Be '21'
        $x.SelectSingleNode('//h:EapMethod/c:AuthorId', $ns).InnerText | Should -Be '311'
        $t = $x.SelectSingleNode('//h:Config/t:EapTtls', $ns)
        $t | Should -Not -BeNullOrEmpty
        @($t.ChildNodes | ForEach-Object LocalName) | Should -Be @('ServerValidation', 'Phase2Authentication', 'Phase1Identity')
        $sv = $t.SelectSingleNode('t:ServerValidation', $ns)
        @($sv.ChildNodes | ForEach-Object LocalName) | Should -Be @('ServerNames', 'TrustedRootCAHash', 'DisablePrompt')
        $sv.SelectSingleNode('t:ServerNames', $ns).InnerText | Should -Be 'radius.wifi.lan'
        ($sv.SelectSingleNode('t:TrustedRootCAHash', $ns).InnerText -replace ' ', '') | Should -Be $CaSha1
        $sv.SelectSingleNode('t:DisablePrompt', $ns).InnerText | Should -Be 'true'
        @($t.SelectSingleNode('t:Phase2Authentication', $ns).ChildNodes | ForEach-Object LocalName) | Should -Be @('PAPAuthentication')
        $t.SelectSingleNode('t:Phase1Identity/t:IdentityPrivacy', $ns).InnerText | Should -Be 'true'
        $t.SelectSingleNode('t:Phase1Identity/t:AnonymousIdentity', $ns).InnerText | Should -Be 'anonymous'
    }

    It '<Auth> 的設定檔在 MSM 之後關掉這個網路的隨機硬體位址' -ForEach @(
        @{ Auth = 'WPA3ENT' }, @{ Auth = 'WPA2' }
    ) {
        [xml]$x = New-WlanProfileXml -Authentication $Auth
        $last = $x.DocumentElement.LastChild
        $last.LocalName | Should -BeExactly 'MacRandomization'
        $last.NamespaceURI | Should -BeExactly 'http://www.microsoft.com/networking/WLAN/profile/v3'
        $last.PreviousSibling.LocalName | Should -BeExactly 'MSM'
        @($last.ChildNodes | ForEach-Object LocalName) | Should -Be @('enableRandomization')
        $last.FirstChild.NamespaceURI | Should -BeExactly $last.NamespaceURI
        $last.FirstChild.InnerText | Should -BeExactly 'false'
    }

    It '設定檔裡沒有帳號密碼' {
        $x = New-WlanProfileXml -Authentication WPA3ENT
        $x | Should -Not -Match 'UserName|Password|keyMaterial'
    }

    It 'Security 預設為 WPA2' {
        $Security | Should -Be 'WPA2'
    }

    It '網卡支援 WPA3-Enterprise 時選 WPA3ENT' {
        Select-LabAuthentication -DriverText 'WPA2-Enterprise CCMP WPA3-Enterprise CCMP' | Should -Be 'WPA3ENT'
    }

    It '網卡不支援 WPA3-Enterprise 時選 WPA2' {
        Select-LabAuthentication -DriverText 'WPA2-Enterprise CCMP WPA3-Personal CCMP' | Should -Be 'WPA2'
    }

    It '中文 Windows 只支援 WPA3-企業 192 位元時選 WPA2' {
        Select-LabAuthentication -DriverText "WPA2-企業 CCMP`nWPA3-企業 192 位元 GCMP-256" | Should -Be 'WPA2'
    }

    It '只支援 WPA3-Enterprise 192 位元時選 WPA2' {
        Select-LabAuthentication -DriverText 'WPA2-Enterprise CCMP WPA3-Enterprise 192 Bits GCMP-256' | Should -Be 'WPA2'
    }

    It '中文 Windows 的 netsh 輸出也認得 WPA3-Enterprise' {
        Select-LabAuthentication -DriverText "支援的驗證與加密:`n    WPA2-企業       CCMP`n    WPA3-企業       CCMP" | Should -Be 'WPA3ENT'
    }

    It '只支援 Windows 11:組建 <Build> 停止' -ForEach @(@{ Build = 19045 }, @{ Build = 17763 }) {
        { Assert-LabWindows -Build $Build } | Should -Throw '*Windows 11*'
    }

    It 'Windows 11(組建 <Build>)可以執行' -ForEach @(@{ Build = 22000 }, @{ Build = 26100 }) {
        { Assert-LabWindows -Build $Build } | Should -Not -Throw
    }
}

Describe 'Install-LabProfile' {
    BeforeAll {
        function global:netsh { }
    }
    BeforeEach {
        $script:Calls = [System.Collections.Generic.List[string]]::new()
        $script:Work = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid())
        New-Item -ItemType Directory $Work | Out-Null
        $script:FailAuth = @()
        Mock netsh {
            $line = $args -join ' '
            $Calls.Add($line)
            $global:LASTEXITCODE = 0
            if ($line -match '^wlan export profile name=\S+ folder=(.+)$' -and $HadOld) {
                Set-Content -Path (Join-Path $Matches[1] 'Wi-Fi-old.xml') -Value '<old/>'
            }
            if ($line -match '^wlan add profile filename=(\S+)') {
                $f = $Matches[1]
                $c = Get-Content -Raw $f
                foreach ($a in $FailAuth) { if ($c -match "<authentication>$a</authentication>") { $global:LASTEXITCODE = 1 } }
            }
        }
    }
    AfterEach { Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue }

    It '第一個驗證方式成功就用它，不還原舊設定' {
        $script:HadOld = $true
        Install-LabProfile -Order 'WPA3ENT', 'WPA2' -Dir $Work | Should -Be 'WPA3ENT'
        @($Calls | Where-Object { $_ -match 'Wi-Fi-old\.xml' }) | Should -BeNullOrEmpty
    }

    It 'WPA3ENT 加入失敗時改用 WPA2' {
        $script:HadOld = $false
        $script:FailAuth = @('WPA3ENT')
        Install-LabProfile -Order 'WPA3ENT', 'WPA2' -Dir $Work | Should -Be 'WPA2'
    }

    It '全部失敗時把原本同名的設定加回去' {
        $script:HadOld = $true
        $script:FailAuth = @('WPA3ENT', 'WPA2')
        Install-LabProfile -Order 'WPA3ENT', 'WPA2' -Dir $Work | Should -BeNullOrEmpty
        $Calls[-1] | Should -Match 'wlan add profile filename=\S*Wi-Fi-old\.xml'
        $e = [array]::IndexOf($Calls.ToArray(), ($Calls | Where-Object { $_ -match '^wlan export profile' } | Select-Object -First 1))
        $d = [array]::IndexOf($Calls.ToArray(), ($Calls | Where-Object { $_ -match '^wlan delete profile' } | Select-Object -First 1))
        $e | Should -BeLessThan $d
    }
}

Describe '一鍵設定的結束碼' {
    BeforeAll {
        $src = (Get-Content -Raw $Ps1).
            Replace("[Environment]::OSVersion.Platform -ne 'Win32NT'", '$false').
            Replace('Assert-LabWindows -Build ([Environment]::OSVersion.Version.Build)', 'Assert-LabWindows -Build 26100').
            Replace("[System.Security.Cryptography.X509Certificates.X509Store]::new('Root', 'CurrentUser')", '[pscustomobject]@{ Certificates = @([pscustomobject]@{ Thumbprint = $CaSha1 }) } | Add-Member ScriptMethod Open { } -PassThru | Add-Member ScriptMethod Close { } -PassThru')
        $script:Full = Join-Path $TestDrive 'full.ps1'
        Set-Content -LiteralPath $Full -Value $src -Encoding utf8BOM
        function global:netsh {
            $line = $args -join ' '
            $global:LASTEXITCODE = 0
            if ($line -match '^wlan add profile' -and $global:AddFails) { $global:LASTEXITCODE = 1 }
            if ($line -match '^wlan connect') { $global:LASTEXITCODE = 1; 'The network specified by profile "LabWiFi" is not available to connect.' }
        }
    }
    AfterAll {
        Remove-Item function:global:netsh -ErrorAction SilentlyContinue
        Remove-Variable -Scope Global AddFails -ErrorAction SilentlyContinue
    }

    It '寫入設定失敗時停止，不回傳 0' {
        $global:AddFails = $true
        { & $Full --lang zh *>&1 | Out-Null } | Should -Throw '*加入 Wi-Fi 設定失敗*'
        { & $Full --lang en *>&1 | Out-Null } | Should -Throw '*Could not add the Wi-Fi profile*'
    }

    It '寫入成功但連線要求失敗時只提示手動連線，結束碼 0' {
        $global:AddFails = $false
        { $script:Screen = & $Full --lang zh *>&1 | Out-String } | Should -Not -Throw
        $LASTEXITCODE | Should -Be 0
        $Screen | Should -Match '已加入 LabWiFi 的設定\(WPA2\)'
        $Screen | Should -Match '設定已寫入'
        $Screen | Should -Match '從右下角 Wi-Fi 清單點 LabWiFi 連線'
        $script:Screen = & $Full -Security WPA2 --lang en *>&1 | Out-String
        $LASTEXITCODE | Should -Be 0
        $Screen | Should -Match 'Added the LabWiFi profile \(WPA2\)'
        $Screen | Should -Not -Match '[\u4e00-\u9fff]'
    }

    It '沒給 --lang 時系統語言 <Culture> 用 <Expected>' -ForEach @(
        @{ Culture = 'zh-TW'; Expected = '已加入' }
        @{ Culture = 'zh-Hans-CN'; Expected = '已加入' }
        @{ Culture = 'en-US'; Expected = 'Added' }
        @{ Culture = 'ja-JP'; Expected = 'Added' }
    ) {
        $global:AddFails = $false
        Mock Get-UICulture { [pscustomobject]@{ Name = $Culture } }
        & $Full -NoConnect *>&1 | Out-String | Should -Match $Expected
    }

    It '不認得的參數 <Bad> 停止' -ForEach @(@{ Bad = @('--lang') }, @{ Bad = @('--lang', 'fr') }, @{ Bad = @('extra') }) {
        { & $Full @Bad *>&1 | Out-Null } | Should -Throw '*--lang en|zh*'
    }

    It '用 -File 執行時接受 --lang <Lang>，可以和原本的參數一起用' -ForEach @(
        @{ Lang = 'zh'; Expected = '這個腳本只能在 Windows 執行' }
        @{ Lang = 'en'; Expected = 'This script runs only on Windows' }
    ) {
        $target = $Ps1
        $shell = 'pwsh'
        if ($IsWindows) {
            $guard = "[Environment]::OSVersion.Platform -ne 'Win32NT'"
            $src = Get-Content -Raw $Ps1
            $src.Contains("if ($guard) { throw") | Should -BeTrue -ErrorAction Stop
            $target = Join-Path $TestDrive 'guarded.ps1'
            Set-Content -LiteralPath $target -Value $src.Replace($guard, '$true') -Encoding utf8BOM
            $shell = 'powershell'
        }
        $previous = [Console]::OutputEncoding
        try {
            [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
            foreach ($extra in @(), @('-Remove'), @('-NoConnect', '-Security', 'Auto')) {
                $text = & $shell -NoProfile -ExecutionPolicy Bypass -File $target @extra --lang $Lang 2>&1 | Out-String
                $LASTEXITCODE | Should -Be 1
                $text | Should -Match "(?m)^[^'`"]*$Expected"
            }
        } finally {
            [Console]::OutputEncoding = $previous
        }
    }
}

Describe 'wifi-windows.cmd' {
    It '只對這個腳本用 Bypass,並把參數傳過去' {
        $c = Get-Content -Raw (Join-Path $Kit 'wifi-windows.cmd')
        $c | Should -Match '-ExecutionPolicy Bypass'
        $c | Should -Match '-File "%~dp0scripts\\wifi-windows\.ps1" %\*'
        $c | Should -Not -Match 'Set-ExecutionPolicy'
    }

    It '保留 PowerShell 的結束代碼' {
        $c = Get-Content -Raw (Join-Path $Kit 'wifi-windows.cmd')
        $c | Should -Match 'set "rc=%errorlevel%"'
        $c | Should -Match 'exit /b %rc%'
    }
}

Describe 'wifi-windows.ps1' {
    It '選 <Choice>、系統語言 <Culture>、參數 <Params> 時只執行對應腳本、傳遞語言並傳回結束碼' -ForEach @(
        @{ Choice = '1'; Culture = 'zh-TW'; Params = @(); Output = 'mac --lang zh'; Code = 3; Ask = '請輸入 1 或 2' }
        @{ Choice = '2'; Culture = 'zh-TW'; Params = @(); Output = 'setup --lang zh'; Code = 5; Ask = '請輸入 1 或 2' }
        @{ Choice = '1'; Culture = 'fr-FR'; Params = @(); Output = 'mac --lang en'; Code = 3; Ask = 'Enter 1 or 2' }
        @{ Choice = '2'; Culture = 'zh-TW'; Params = @('--lang', 'en'); Output = 'setup --lang en'; Code = 5; Ask = 'Enter 1 or 2' }
    ) {
        Mock Get-UICulture { [pscustomobject]@{ Name = $Culture } }
        $script:Asked = @{}
        Mock Read-Host { $Asked.Text = "$Prompt"; $Choice }
        Copy-Item (Join-Path $Kit 'scripts/wifi-windows.ps1') $TestDrive
        Set-Content (Join-Path $TestDrive 'wifi-mac-windows.ps1') '"mac $args"; exit 3'
        Set-Content (Join-Path $TestDrive 'wifi-setup-windows.ps1') '"setup $args"; exit 5'
        $result = & (Join-Path $TestDrive 'wifi-windows.ps1') @Params
        $LASTEXITCODE | Should -Be $Code
        $result | Should -BeExactly $Output
        $Asked.Text | Should -BeExactly $Ask
    }
}

Describe 'wifi-mac-windows' {
    BeforeAll {
        function Get-NetAdapter { param([switch]$Physical) }
        function hostname { 'sample' }
    }
    It '列出實體卡，中文模式仍交回英文檔案' {
        Mock Get-NetAdapter {
            [pscustomobject]@{ Name='Radio'; PhysicalMediaType='Native 802.11'; MacAddress='00-00-5E-00-53-01'; PermanentAddress='00005E005302'; InterfaceDescription='Sample Radio A'; PnPDeviceID='PCI\VEN_0000'; Status='Up' }
            [pscustomobject]@{ Name='Wired Permanent Hostname LAN'; PhysicalMediaType='802.3'; MacAddress='00-00-5E-00-53-03'; PermanentAddress='00005E005303' }
            [pscustomobject]@{ Name='USB  <== Wi-Fi Radio'; PhysicalMediaType='Native 802.11'; MacAddress='00-00-5E-00-53-04'; PermanentAddress='00005E005304'; InterfaceDescription='Sample Radio B'; PnPDeviceID='USB\VID_0000'; Status='Disconnected' }
        }
        $scripts = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'scripts')
        $scriptPath = Join-Path $scripts.FullName 'wifi-mac-windows.ps1'
        $testHome = Join-Path $TestDrive 'home'
        $testDesktop = Join-Path $testHome 'Desktop'
        New-Item -ItemType Directory -Path $testDesktop -Force | Out-Null
        $source = Get-Content -Raw (Join-Path $Kit 'scripts/wifi-mac-windows.ps1')
        $source = $source.Replace("[Environment]::GetFolderPath('DesktopDirectory')", '$testDesktop').Replace('$HOME', '$testHome')
        Set-Content -LiteralPath $scriptPath -Value $source -Encoding utf8BOM
        $file = Join-Path $TestDrive 'mac-sample.txt'
        $desktopFile = Join-Path $testDesktop 'mac-sample.txt'
        $homeFile = Join-Path $testHome 'mac-sample.txt'

        $screen = & $scriptPath --lang en | Out-String
        $screen | Should -Match '  <== Use this one\r?\n    Built-in, Sample Radio A, connected\r?\n'
        $screen | Should -Match 'Register this address: 00-00-5E-00-53-02\r?\n$'
        $screen | Should -Match 'Give this file to the lab administrator'
        $screen | Should -Match ([regex]::Escape($file))
        Should -Invoke Get-NetAdapter -ParameterFilter { $Physical } -Times 1
        $desktopFile | Should -Not -Exist
        $report = Get-Content -Raw $file
        @($report -split '\r?\n' | Where-Object { $_ }) | Should -Be @(
            'Hostname: sample'
            'Radio (Wi-Fi) MAC: 00-00-5E-00-53-01  Permanent MAC: 00-00-5E-00-53-02  <== Wi-Fi'
            '    Built-in, Sample Radio A, connected'
            'Wired Permanent Hostname LAN (Wired) MAC: 00-00-5E-00-53-03'
            'USB  <== Wi-Fi Radio (Wi-Fi) MAC: 00-00-5E-00-53-04'
            '    USB, Sample Radio B, not connected'
            'Register this address: 00-00-5E-00-53-02'
        )
        $report | Should -Match '(?s)sample.*Radio.*Wi-Fi.*00-00-5E-00-53-01.*Permanent.*00-00-5E-00-53-02.*<== Wi-Fi.*LAN.*Wired'
        ([regex]::Matches($report, '00-00-5E-00-53-03')).Count | Should -Be 1
        Remove-Item $file
        $screen = & $scriptPath --lang zh | Out-String
        $screen | Should -Match '把這個檔案交給管理者'
        $screen | Should -Match '(?s)主機名稱.*Radio （無線網卡）MAC 位址：.*永久 MAC 位址：.*<== 用這張.*Wired Permanent Hostname LAN （有線）MAC 位址：'
        $screen | Should -Match 'USB  <== Wi-Fi Radio （無線網卡）MAC 位址：00-00-5E-00-53-04\r?\n    USB，Sample Radio B，未連線'
        $screen | Should -Match '請登記這個位址：00-00-5E-00-53-02\r?\n$'
        $screen | Should -Not -Match '(?m)^Hostname: | \(Wi-Fi\) MAC: | \(Wired\) MAC: |  Permanent MAC: |  <== Wi-Fi\r?$'
        $screen | Should -Match ([regex]::Escape($file))
        Get-Content -Raw $file | Should -Be $report
        $desktopFile | Should -Not -Exist

        Remove-Item $file
        New-Item -ItemType Directory -Path $file | Out-Null
        (& $scriptPath | Out-String) | Should -Match ([regex]::Escape($desktopFile))
        Get-Content -Raw $desktopFile | Should -Be $report
        $homeFile | Should -Not -Exist

        Remove-Item -Recurse $testDesktop
        $testDesktop = ''
        (& $scriptPath | Out-String) | Should -Match ([regex]::Escape($homeFile))
        Get-Content -Raw $homeFile | Should -Be $report
    }

    Context '標示要登記的網卡' {
        BeforeAll {
            $dir = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'mark/scripts') -Force
            $script:MarkScript = Join-Path $dir.FullName 'wifi-mac-windows.ps1'
            Copy-Item (Join-Path $Kit 'scripts/wifi-mac-windows.ps1') $MarkScript
            $script:MarkFile = Join-Path $TestDrive 'mark/mac-sample.txt'
            function New-Radio($n, $bus, $status, $permanent = "00005E00530$n") {
                [pscustomobject]@{ Name="Radio$n"; PhysicalMediaType='Native 802.11'; MacAddress="00-00-5E-00-53-0$n"; PermanentAddress=$permanent; InterfaceDescription="Sample $n"; PnPDeviceID=$bus; Status=$status }
            }
        }

        It '<Case>' -ForEach @(
            @{ Case = '一張就標示它'; Radios = @(, @(1, 'USB\A', 'Disconnected')); Marked = 'Radio1' }
            @{ Case = '多張時標示唯一已連線的'; Radios = @(@(1, 'PCI\A', 'Disconnected'), @(2, 'USB\A', 'Up')); Marked = 'Radio2' }
            @{ Case = '都沒連線時標示唯一內建的'; Radios = @(@(1, 'USB\A', 'Disconnected'), @(2, 'PCI\A', 'Disconnected')); Marked = 'Radio2' }
            @{ Case = '分不出來就都不標'; Radios = @(@(1, 'USB\A', 'Up'), @(2, 'USB\B', 'Up')); Marked = $null }
        ) {
            Mock Get-NetAdapter { foreach ($r in $Radios) { New-Radio @r } }
            $screen = (& $MarkScript --lang en | Out-String).TrimEnd()
            $rows = @(Get-Content $MarkFile | Where-Object { $_.EndsWith('  <== Wi-Fi') })
            if ($Marked) {
                $rows.Count | Should -Be 1
                $rows[0] | Should -Match "^$Marked "
                $screen | Should -Match 'Register this address: 00-00-5E-00-53-0\d$'
            } else {
                $rows.Count | Should -Be 0
                $want = 'More than one Wi-Fi adapter. Choose the one you will use for Wi-Fi and tell the administrator its name.'
                $screen | Should -Match ([regex]::Escape($want) + '$')
                @(Get-Content $MarkFile)[-1] | Should -BeExactly $want
                (& $MarkScript --lang zh | Out-String).TrimEnd() | Should -Match '有多張無線網卡，請選要用來連 Wi-Fi 的那一張，把它的名稱告訴管理者$'
            }
        }

        It '查不到永久位址時標示未知，不要求登記目前的位址' {
            Mock Get-NetAdapter { New-Radio 1 'PCI\A' 'Up' $null }
            $screen = & $MarkScript --lang en | Out-String
            @(Get-Content $MarkFile)[1] | Should -BeExactly 'Radio1 (Wi-Fi) MAC: 00-00-5E-00-53-01  Permanent MAC: unknown  <== Wi-Fi'
            $screen | Should -Not -Match 'Register this address'
            $screen | Should -Match 'Permanent address not found\. Do not register the address above\.'
            (& $MarkScript --lang zh | Out-String) | Should -Match '永久 MAC 位址：未知'
        }

        It '沒給 --lang 時系統語言 <Culture> 開頭是 <Expected>，參數不對就停止' -ForEach @(
            @{ Culture = 'zh-TW'; Expected = '主機名稱' }, @{ Culture = 'de-DE'; Expected = 'Hostname' }
        ) {
            Mock Get-NetAdapter { New-Radio 1 'PCI\A' 'Up' }
            Mock Get-UICulture { [pscustomobject]@{ Name = $Culture } }
            (& $MarkScript | Out-String) | Should -Match "^$Expected"
            { & $MarkScript --lang fr } | Should -Throw '*--lang en|zh*'
        }
    }
}

Describe 'Windows 實機' {
    BeforeAll {
        if ($IsWindows) {
            Remove-Item function:global:netsh -ErrorAction SilentlyContinue
            $script:WinPs = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
            $script:OriginalOutputEncoding = [Console]::OutputEncoding
            [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

            function Invoke-WinPs([string]$Command) {
                & $WinPs -NoProfile -ExecutionPolicy Bypass -Command "[Console]::OutputEncoding = [Text.UTF8Encoding]::new(`$false); $Command; exit `$LASTEXITCODE" 2>&1 | Out-String
            }
        }
    }

    AfterAll {
        if ($IsWindows) {
            [Console]::OutputEncoding = $OriginalOutputEncoding
        }
    }

    It 'Windows 實機:wifi-mac-windows.ps1 用 Windows PowerShell 和真的 Get-NetAdapter 列出每張實體網卡' -Skip:(-not $IsWindows) {
        $scripts = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'mac/scripts') -Force
        $scriptPath = Join-Path $scripts.FullName 'wifi-mac-windows.ps1'
        Copy-Item (Join-Path $Kit 'scripts/wifi-mac-windows.ps1') $scriptPath

        $screen = Invoke-WinPs "& '$scriptPath' --lang en"
        $LASTEXITCODE | Should -Be 0
        $name = hostname
        $report = Join-Path $TestDrive "mac/mac-$name.txt"
        $report | Should -Exist
        $screen | Should -Match 'Give this file to the lab administrator'
        $screen | Should -Match ([regex]::Escape($report))

        $lines = @(Get-Content $report)
        $lines[0] | Should -BeExactly "Hostname: $name"
        $adapters = @(Get-NetAdapter -Physical)
        $adapters.Count | Should -BeGreaterThan 0
        $wifiCount = @($adapters | Where-Object PhysicalMediaType -match '802\.11').Count
        $lines.Count | Should -Be ($adapters.Count + 1 + $wifiCount + [int]($wifiCount -gt 0))
        $marked = @($lines | Where-Object { $_.EndsWith('  <== Wi-Fi') }).Count
        $marked | Should -BeLessOrEqual 1
        if ($wifiCount -eq 1) { $marked | Should -Be 1 }
        $macCount = 0
        foreach ($a in $adapters) {
            $rows = @($lines | Where-Object { $_.StartsWith("$($a.Name) (") })
            $rows.Count | Should -Be 1
            $line = $rows[0]
            if ($a.PhysicalMediaType -match '802\.11') {
                $line | Should -Match ' \(Wi-Fi\) MAC: '
            } else {
                $line | Should -Match ' \(Wired\) MAC: '
                $line | Should -Not -Match '<== Wi-Fi'
            }
            if (-not $a.MacAddress -and -not $a.PermanentAddress) {
                Write-Host "網卡 $($a.Name) 沒有 MAC，略過 MAC 比對"
                continue
            }
            $macCount++
            if ($a.MacAddress) {
                $line | Should -Match ([regex]::Escape(" MAC: $($a.MacAddress)"))
            }
            $line | Should -MatchExactly '^.+ \((Wi-Fi|Wired)\) MAC: [0-9A-F]{2}(-[0-9A-F]{2}){5}(  Permanent MAC: ([0-9A-F]{2}(-[0-9A-F]{2}){5}|unknown))?(  <== Wi-Fi)?$'
        }
        $macCount | Should -BeGreaterThan 0

        $englishReport = Get-Content -Raw $report
        Remove-Item $report
        $screen = Invoke-WinPs "& '$scriptPath' --lang zh"
        $LASTEXITCODE | Should -Be 0
        $screen | Should -Match '把這個檔案交給管理者'
        Get-Content -Raw $report | Should -BeExactly $englishReport
    }

    It 'Windows 實機:中文模式用 Windows PowerShell 執行時，只把行尾的 <== Wi-Fi 換成中文' -Skip:(-not $IsWindows) {
        $scripts = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'zh/scripts') -Force
        $scriptPath = Join-Path $scripts.FullName 'wifi-mac-windows.ps1'
        Copy-Item (Join-Path $Kit 'scripts/wifi-mac-windows.ps1') $scriptPath
        $fake = "function Get-NetAdapter { param([switch]`$Physical) [pscustomobject]@{ Name='USB  <== Wi-Fi Radio'; PhysicalMediaType='Native 802.11'; MacAddress='00-00-5E-00-53-01'; PermanentAddress='00005E005302'; InterfaceDescription='Sample Radio'; PnPDeviceID='USB\VID_0000'; Status='Up' }; [pscustomobject]@{ Name='Wired Permanent Hostname LAN'; PhysicalMediaType='802.3'; MacAddress='00-00-5E-00-53-03'; PermanentAddress='00005E005303' } }"

        $screen = Invoke-WinPs "$fake; 'PSVersion ' + `$PSVersionTable.PSVersion; & '$scriptPath' --lang zh"
        $LASTEXITCODE | Should -Be 0
        Write-Host $screen
        $screen | Should -Match '(?m)^PSVersion 5\.1\.'
        $lines = $screen -split '\r?\n'
        $lines | Should -Contain "主機名稱：$(hostname)"
        $lines | Should -Contain 'USB  <== Wi-Fi Radio （無線網卡）MAC 位址：00-00-5E-00-53-01  永久 MAC 位址：00-00-5E-00-53-02  <== 用這張'
        $lines | Should -Contain '    USB，Sample Radio，已連線'
        $lines | Should -Contain '請登記這個位址：00-00-5E-00-53-02'
        $lines | Should -Contain 'Wired Permanent Hostname LAN （有線）MAC 位址：00-00-5E-00-53-03'

        $report = @(Get-Content (Join-Path $TestDrive "zh/mac-$(hostname).txt"))
        $report | Should -Be @(
            "Hostname: $(hostname)"
            'USB  <== Wi-Fi Radio (Wi-Fi) MAC: 00-00-5E-00-53-01  Permanent MAC: 00-00-5E-00-53-02  <== Wi-Fi'
            '    USB, Sample Radio, connected'
            'Wired Permanent Hostname LAN (Wired) MAC: 00-00-5E-00-53-03'
            'Register this address: 00-00-5E-00-53-02'
        )
    }

    It 'Windows 實機:wifi-windows.ps1 選 1 用 Windows PowerShell 執行真的查 MAC 腳本並傳回結束碼 0' -Skip:(-not $IsWindows) {
        $scripts = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'menu/scripts') -Force
        $scriptPath = Join-Path $scripts.FullName 'wifi-windows.ps1'
        Copy-Item (Join-Path $Kit 'scripts/wifi-windows.ps1') $scriptPath
        Copy-Item (Join-Path $Kit 'scripts/wifi-mac-windows.ps1') $scripts.FullName

        $screen = Invoke-WinPs "function Read-Host { '1' }; & '$scriptPath' --lang zh"
        $LASTEXITCODE | Should -Be 0
        $screen | Should -Match '把這個檔案交給管理者'
        Join-Path $TestDrive "menu/mac-$(hostname).txt" | Should -Exist
    }

    It 'Windows 實機:沒有無線網卡時，真的 netsh wlan show drivers 輸出判定為 WPA2' -Skip:(-not $IsWindows -or $env:GITHUB_ACTIONS -ne 'true') {
        $netsh = Get-Command netsh -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $text = & $netsh wlan show drivers 2>&1 | Out-String
        Write-Host "netsh wlan show drivers exit=$LASTEXITCODE output=$($text.Trim())"
        $text.Trim() -cin @(
            'The Wireless AutoConfig Service (wlansvc) is not running.'
            'There is no wireless interface on the system.'
        ) | Should -BeTrue
        Select-LabAuthentication -DriverText $text | Should -Be 'WPA2'
    }

    It 'Windows 實機:沒有無線網卡時，一鍵設定用真的 netsh 寫入失敗會停止並說明' -Skip:(-not $IsWindows -or $env:GITHUB_ACTIONS -ne 'true') {
        $store = [System.Security.Cryptography.X509Certificates.X509Store]::new('Root', 'CurrentUser')
        $store.Open('ReadOnly')
        try {
            $store.Certificates | Where-Object Thumbprint -eq $CaSha1 | Should -Not -BeNullOrEmpty -ErrorAction Stop
        } finally {
            $store.Close()
        }

        $scripts = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'setup/scripts') -Force
        $scriptPath = Join-Path $scripts.FullName 'wifi-setup-windows.ps1'
        Copy-Item (Join-Path $Kit 'scripts/wifi-setup-windows.ps1') $scriptPath

        $screen = Invoke-WinPs "& '$scriptPath' -Security Auto --lang zh"
        $LASTEXITCODE | Should -Not -Be 0
        $screen | Should -Match '加入 Wi-Fi 設定失敗'
        $screen | Should -Not -Match '已加入'

        $screen = & $WinPs -NoProfile -ExecutionPolicy Bypass -File $scriptPath -Security Auto --lang en 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $screen | Should -Match 'Could not add the Wi-Fi profile'
    }
}
