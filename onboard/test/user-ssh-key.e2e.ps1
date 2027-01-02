$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:LAB_RUNNER -ne 'github-hosted') {
    throw '只在 GitHub 託管的 Windows 測試機上執行'
}

$env:PATH = "$env:WINDIR\System32\OpenSSH;$env:PATH"
if (!(Get-Service sshd -ErrorAction SilentlyContinue)) {
    Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 | Out-Host
}
$bash = "$env:ProgramFiles\Git\bin\bash.exe"
if (!(Test-Path -LiteralPath $bash)) { throw '找不到 Git Bash' }
$registry = 'HKLM:\SOFTWARE\OpenSSH'
if (!(Test-Path $registry)) { New-Item $registry | Out-Null }
New-ItemProperty $registry DefaultShell -Value $bash -PropertyType String -Force | Out-Null
New-ItemProperty $registry DefaultShellCommandOption -Value '-c' -PropertyType String -Force | Out-Null
if ((Get-Service sshd).StartType -eq 'Disabled') { Set-Service sshd -StartupType Manual }
Restart-Service sshd
$names = 'host-a.example.org','host-b.example.org'
[IO.File]::AppendAllText("$env:WINDIR\System32\drivers\etc\hosts","`r`n127.0.0.1 $names`r`n",[Text.Encoding]::ASCII)

$utf8 = [Text.UTF8Encoding]::new($false)
$folder = "$env:RUNNER_TEMP\lab guide"
[void][IO.Directory]::CreateDirectory($folder)
$env:LAB_SOURCE = (Resolve-Path "$PSScriptRoot\..\user-ssh-key.ps1").Path
$env:LAB_GUIDE = "$folder\README.md"
$env:LAB_KEY = "$folder\client"
[IO.File]::WriteAllText($env:LAB_GUIDE, @'
短名稱 | 完整名稱
--- | ---
host-a | `host-a.example.org`
host-b | `host-b.example.org`
'@, $utf8)
ssh-keygen.exe -q -t ed25519 -N '""' -f $env:LAB_KEY
if ($LASTEXITCODE) { throw '建立測試金鑰失敗' }

function Publish-HostKey($Path) {
    $type, $data, $comment = [IO.File]::ReadAllText($Path).Trim() -split ' ',3
    $lines = foreach ($fqdn in $names) { "$fqdn $type $data" }
    [IO.File]::WriteAllText("$folder\known_hosts", ($lines -join "`n")+"`n", $utf8)
}

function Invoke-Client($Action, $Login, $Secret, $Expected) {
    $child = @'
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::InputEncoding = [Text.Encoding]::UTF8
if (![Console]::InputEncoding.GetPreamble().Length) { throw '測試沒有進入 65001 輸入碼頁' }
. $env:LAB_SOURCE --lang zh
$credential = ConvertTo-SecureString $env:LAB_TEST_SECRET -AsPlainText -Force
$env:LAB_TEST_SECRET = $null
function Read-LabPassword {
    [Console]::WriteLine('READ_PASSWORD')
    $credential
}
try {
    exit (Invoke-LabSetup -Action $env:LAB_ACTION -User $env:LAB_LOGIN -Guide $env:LAB_GUIDE -Key $env:LAB_KEY -Yes)
} catch {
    [Console]::Error.WriteLine([string]$_)
    exit 1
}
'@
    $process = [Diagnostics.Process]::new()
    $info = $process.StartInfo
    $info.FileName = 'powershell.exe'
    $info.Arguments = '-NoProfile -NonInteractive -OutputFormat Text -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($child))
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = $info.StandardErrorEncoding = $utf8
    $info.EnvironmentVariables['LAB_ACTION'] = $Action
    $info.EnvironmentVariables['LAB_LOGIN'] = $Login
    $info.EnvironmentVariables['LAB_TEST_SECRET'] = $Secret
    try {
        [void]$process.Start()
        $info.EnvironmentVariables.Remove('LAB_TEST_SECRET')
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(90000)) {
            $process.Kill()
            throw "$Action 逾時"
        }
        $log = $stdout.Result + ($stderr.Result -replace '(?s)<Objs .*?</Objs>','')
        Write-Host $log
        if ($process.ExitCode -ne $Expected) { throw "$Action 結束碼 $($process.ExitCode)，預期 $Expected" }
        return $log
    } finally {
        $process.Dispose()
    }
}

function Assert-KeyLogin([bool]$Allowed) {
    foreach ($fqdn in $names) {
        if ($Allowed) {
            $short = $fqdn.Split('.')[0]
            ssh.exe -o BatchMode=yes -o StrictHostKeyChecking=yes $short true
            if ($LASTEXITCODE) { throw "$short 短名稱登入失敗" }
        } else {
            $diagnostic = "$folder/ssh.log"
            ssh.exe -E $diagnostic -F none -o BatchMode=yes -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes -i $env:LAB_KEY "labsshuser@$fqdn" true
            if ($LASTEXITCODE -ne 255 -or ![IO.File]::ReadAllText($diagnostic).Contains("labsshuser@$($fqdn): Permission denied")) {
                throw "$fqdn 移除後未確認金鑰遭拒"
            }
        }
    }
}

$users = @()
try {
    foreach ($login in 'labsshuser','labsshother') {
        $secret = 'Az9!' + [guid]::NewGuid().ToString('N')
        Write-Host "::add-mask::$secret"
        New-LocalUser -Name $login -Password (ConvertTo-SecureString $secret -AsPlainText -Force) | Out-Null
        $users += $login
        if (Get-LocalGroup 'OpenSSH Users' -ErrorAction SilentlyContinue) {
            Add-LocalGroupMember -Group 'OpenSSH Users' -Member $login
        }
        if ($login -eq 'labsshuser') { $password = $secret }
    }
    $server = "$env:ProgramData\ssh\ssh_host_ed25519_key.pub"
    Publish-HostKey $server
    $log = Invoke-Client setup labsshuser $password 0
    if ($log -notmatch 'READ_PASSWORD') { throw '首次安裝未使用密碼' }
    $log = Invoke-Client setup labsshuser $password 0
    if ($log -match 'READ_PASSWORD' -or [regex]::Matches($log,'已設定 host-[ab]\.example\.org').Count -ne 2) {
        throw '重跑未略過已設定主機'
    }
    Assert-KeyLogin $true
    Publish-HostKey "$env:LAB_KEY.pub"
    $log = Invoke-Client setup labsshuser $password 3
    if ($log -match 'READ_PASSWORD' -or $log -notmatch '主機金鑰不符') { throw '未拒絕錯誤主機金鑰' }
    Publish-HostKey $server
    $log = Invoke-Client setup labsshother $password 1
    if ($log -notmatch "labsshother@$($names[0]): Permission denied" -or $log -match 'labsshother@host-b' -or $log -notmatch '沒有再試其他主機') {
        throw '錯誤密碼未在第一台停止'
    }
    $log = Invoke-Client remove labsshuser $password 0
    if ($log -notmatch 'READ_PASSWORD') { throw '移除未使用密碼' }
    Assert-KeyLogin $false
} catch {
    Get-WinEvent -LogName 'OpenSSH/Operational' -MaxEvents 20 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_.Message }
    throw
} finally {
    foreach ($login in $users) { Remove-LocalUser -Name $login }
    Remove-Item -LiteralPath $folder -Recurse -Force
}
exit 0
