[CmdletBinding(PositionalBinding=$false)]
param(
    [Parameter(Position=0)][string]$Action,
    [string]$User,
    [string]$Guide = "$PSScriptRoot/README.md",
    [string]$Key,
    [string]$New,
    [switch]$Yes,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments)][string[]]$Rest
)

$LabLang = if ((Get-UICulture).Name -like 'zh*') { 'zh' } else { 'en' }
$words = @(@($Action) + @($Rest) | Where-Object { $_ })
$Action = 'setup'
if ($words.Count -and $words[0] -ne '--lang') {
    $Action = $words[0]
    $words = @($words | Select-Object -Skip 1)
}
if ($words.Count) {
    if ($words.Count -ne 2 -or $words[0] -ne '--lang' -or $words[1] -notin 'en','zh') {
        throw 'Usage: user-ssh-key.ps1 [setup|remove] [-User NAME] [-Guide FILE] [-Key PATH | -New PATH] [-Yes] [--lang en|zh]'
    }
    $LabLang = $words[1]
}
function Get-LabText([string]$En, [string]$Zh) { if ($LabLang -eq 'zh') { $Zh } else { $En } }

$LabUtf8 = [Text.UTF8Encoding]::new($false)
$LabBytes = [Text.Encoding]::GetEncoding(28591)

function Get-LabProgram([string]$Name) {
    $path = "$env:SystemRoot\System32\OpenSSH\$Name.exe"
    if ($env:SystemRoot -and [IO.File]::Exists($path)) { return $path }
    (Get-Command $Name -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
}

function ConvertTo-LabArgument([string]$Value) {
    $escaped = $Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1'
    '"' + $escaped + '"'
}

function Invoke-LabSsh {
    param(
        [string[]]$Arguments,
        [string]$InputText = '',
        [switch]$Keygen,
        [switch]$Interactive,
        [switch]$ShowError,
        [securestring]$Password,
        [string]$Askpass
    )
    $process = [Diagnostics.Process]::new()
    $info = $process.StartInfo
    $program = 'ssh'
    if ($Keygen) { $program = 'ssh-keygen' }
    $info.FileName = Get-LabProgram $program
    $info.UseShellExecute = $false
    $info.Arguments = ($Arguments | ForEach-Object { ConvertTo-LabArgument $_ }) -join ' '
    $info.RedirectStandardInput = $true
    $captureOutput = $Keygen -or $Arguments[0] -ceq '-V'
    $info.RedirectStandardOutput = $captureOutput
    $info.RedirectStandardError = !$Interactive
    if ($captureOutput) { $info.StandardOutputEncoding = $LabBytes }
    if (!$Interactive) { $info.StandardErrorEncoding = $LabUtf8 }
    $environment = $info.EnvironmentVariables
    foreach ($name in 'SSH_ASKPASS','SSH_ASKPASS_REQUIRE','LAB_SSH_PASSWORD') {
        $environment.Remove($name)
    }
    try {
        try {
            if ($Password) {
                $environment['SSH_ASKPASS'] = $Askpass
                $environment['SSH_ASKPASS_REQUIRE'] = 'force'
                $environment['DISPLAY'] = 'x'
                $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Password)
                try {
                    $environment['LAB_SSH_PASSWORD'] = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
                } finally {
                    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
                }
            }
            $inputEncoding = [Console]::InputEncoding
            if ($inputEncoding.GetPreamble().Length) { [Console]::InputEncoding = $LabUtf8 }
            [void]$process.Start()
        } finally {
            if ($inputEncoding -and $inputEncoding.GetPreamble().Length) { [Console]::InputEncoding = $inputEncoding }
            $environment.Remove('LAB_SSH_PASSWORD')
        }
        $output = ''
        $diagnostic = ''
        if ($captureOutput) { $stdout = $process.StandardOutput.ReadToEndAsync() }
        if (!$Interactive) {
            $reader = $process.StandardError
            $buffer = [char[]]::new(4096)
            $stderr = $reader.ReadAsync($buffer, 0, $buffer.Length)
        }
        try {
            if ($InputText) {
                $bytes = $LabUtf8.GetBytes($InputText.Replace("`r`n", "`n"))
                $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            }
            $process.StandardInput.BaseStream.Close()
        } catch [IO.IOException] { }
        if (!$Interactive) {
            $messages = [Text.StringBuilder]::new()
            while (($count = $stderr.GetAwaiter().GetResult()) -gt 0) {
                [void]$messages.Append($buffer, 0, $count)
                if ($ShowError) { [Console]::Error.Write($buffer, 0, $count) }
                $stderr = $reader.ReadAsync($buffer, 0, $buffer.Length)
            }
            $diagnostic = $messages.ToString()
        }
        $process.WaitForExit()
        if ($captureOutput) { $output = $stdout.GetAwaiter().GetResult() }
        [pscustomobject]@{ Code = $process.ExitCode; Output = $output; Diagnostic = $diagnostic }
    } finally {
        $process.Dispose()
    }
}

function Test-ManagedComputer {
    try {
        $system = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        if ($system.PartOfDomain -ne $false) { return $true }
        $path = 'HKLM:\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\JoinInfo'
        if (!(Test-Path -LiteralPath $path -ErrorAction Stop)) { return $false }
        return @(Get-ChildItem -LiteralPath $path -ErrorAction Stop).Count -gt 0
    } catch {
        return $true
    }
}

function Read-LabPassword {
    Read-Host (Get-LabText 'Login password (used for all hosts, not shown)' '登入密碼（所有主機共用，不會顯示）') -AsSecureString
}

function Get-LabPassword {
    if (Test-ManagedComputer) {
        Write-Host (Get-LabText 'This computer is managed or its status is unknown. SSH will ask for the password for each host' '電腦由公司管理或無法確認管理狀態，由 SSH 逐台詢問密碼')
        return
    }
    $version = Invoke-LabSsh -Arguments '-V'
    if ($version.Code -ne 0 -or ($version.Diagnostic + $version.Output) -notmatch 'OpenSSH_(?:for_Windows_)?(\d+)\.(\d+)' -or
        [int]$Matches[1] -lt 8 -or ([int]$Matches[1] -eq 8 -and [int]$Matches[2] -lt 6)) {
        Write-Host (Get-LabText 'Sharing one password requires OpenSSH 8.6 or later. SSH will ask for the password for each host' '需要 OpenSSH 8.6 以上才能共用密碼，由 SSH 逐台詢問密碼')
        return
    }
    try { $secret = Read-LabPassword } catch { return }
    if ($secret -and $secret.Length) { return $secret }
    if ($secret) { $secret.Dispose() }
}

function Resolve-LabPath([string]$Path) {
    $Path = $Path.Replace('\','/')
    if ($Path.StartsWith('~/')) { $Path = "$env:USERPROFILE/" + $Path.Substring(2) }
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path).Replace('\','/')
}

function Read-LabLines([string]$Path) {
    $text = $LabBytes.GetString([IO.File]::ReadAllBytes($Path)) -replace '^\xEF\xBB\xBF',''
    if ($text) { $text -replace '\r?\n\z','' -split '\r?\n' }
}

function Write-LabFile([string]$Path, [string]$Content, [Text.Encoding]$Encoding = $LabUtf8) {
    $temp = "$Path.$([IO.Path]::GetRandomFileName())"
    try {
        [IO.File]::WriteAllText($temp, $Content.Replace("`r`n","`n"), $Encoding)
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temp, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($temp, $Path)
        }
    } finally {
        [IO.File]::Delete($temp)
    }
}

function Get-LabHosts([string]$Guide) {
    $seen = @{}
    $column = -1
    foreach ($line in [IO.File]::ReadAllLines($Guide, $LabUtf8)) {
        if (!$line.Contains('|')) { $column = -1; continue }
        $cells = ($line -replace '^\s*\|','').Split('|')
        for ($i = 0; $i -lt $cells.Length; $i++) {
            $cells[$i] = $cells[$i].Trim()
            if ($cells[$i] -eq '完整名稱') { $column = $i }
        }
        if ($column -lt 0 -or $cells[$column] -cnotmatch '^`([a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z0-9-]+)`$') { continue }
        $fqdn = $Matches[1]
        $short = $cells[0] -replace '^`|`$',''
        if ($short -cmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$' -and !$seen.ContainsKey($fqdn)) {
            $seen[$fqdn] = $true
            [pscustomobject]@{ Short = $short; Fqdn = $fqdn }
        }
    }
}

function Get-LabValue($Lines, $Hosts, $Field, $Action) {
    $all = [Collections.Generic.HashSet[string]]::new()
    $part = [Collections.Generic.HashSet[string]]::new()
    $found = $selected = $false
    foreach ($line in $Lines) {
        $fields = $line.Trim() -split '\s+'
        if ($fields[0] -ceq 'Host') {
            $selected = $false
            foreach ($item in ($fields | Select-Object -Skip 1)) {
                if ($Hosts.Fqdn -contains $item) { $found = $selected = $true }
            }
        }
        if ($fields[0] -ceq $Field) {
            $value = $line.Trim() -replace '^\S+\s+','' -replace '^"(.*)"$','$1'
            [void]$all.Add($value)
            if ($selected) { [void]$part.Add($value) }
        }
    }
    if ($Field -eq 'IdentityFile' -and ($found -or $Action -eq 'remove')) { $all = $part }
    if ($all.Count -eq 1) { $all }
}

function Select-LabKey($Directory, $Lines, $Hosts, $Action) {
    $saved = Get-LabValue $Lines $Hosts IdentityFile $Action
    if ($saved) {
        $saved = Resolve-LabPath $saved
        if ([IO.File]::Exists("$saved.pub")) { return $false, $saved }
    }
    if ($Action -eq 'remove') { throw (Get-LabText 'remove requires -Key' 'remove 需要 -Key') }
    $default = "$Directory/id_ed25519"
    $options = @(
        if ([IO.Directory]::Exists($Directory)) {
            foreach ($file in ([IO.Directory]::GetFiles($Directory,'*.pub') | Sort-Object)) {
                $path = $file.Substring(0, $file.Length - 4)
                if ([IO.File]::Exists($path)) { $path }
            }
        }
    )
    if (!$options.Count) { return $true, $default }
    if ($options.Count -eq 1) { return $false, $options[0] }
    $options += (Get-LabText 'Create a new key' '建立新的')
    for ($i = 0; $i -lt $options.Count; $i++) { Write-Host "$($i+1)) $($options[$i])" }
    do {
        $choice = Read-Host (Get-LabText 'Choose a key number' '請選擇金鑰編號')
        if ($null -eq $choice) { throw (Get-LabText 'No key selected' '未選擇金鑰') }
        $index = $choice -as [int]
    } until ($index -ge 1 -and $index -le $options.Count)
    if ($index -lt $options.Count) { return $false, $options[$index-1] }
    $path = Read-Host (Get-LabText "New private key path [$default]" "新私鑰路徑 [$default]")
    if (!$path) { $path = $default }
    return $true, $path
}

function Write-LabConfig($Directory, $Lines, $Hosts, $Action, $User, $Key) {
    $lab = "$Directory/config.d/lab-hosts.conf"
    $config = "$Directory/config"
    $keep = $false
    $content = [Text.StringBuilder]::new()
    foreach ($line in $Lines) {
        $fields = $line.Trim() -split '\s+'
        if ($fields[0] -ceq 'Host') { $keep = $Hosts.Fqdn -notcontains $fields[2] }
        if ($keep) { [void]$content.Append("$line`n") }
    }
    if ($Action -eq 'remove') {
        if ($content.Length) { Write-LabFile $lab $content.ToString() }
        elseif ([IO.File]::Exists($lab)) { [IO.File]::Delete($lab) }
        return
    }
    [void][IO.Directory]::CreateDirectory("$Directory/config.d")
    foreach ($entry in $Hosts) {
        $fqdn = $entry.Fqdn
        [void]$content.Append("Host $($entry.Short) $fqdn`n    HostName $fqdn`n    User $User`n    IdentityFile `"$Key`"`n    IdentitiesOnly yes`n`n")
    }
    Write-LabFile $lab $content.ToString()
    $include = 'Include config.d/*.conf'
    $content = [Text.StringBuilder]::new("$include`n")
    if ([IO.File]::Exists($config)) {
        foreach ($line in Read-LabLines $config) {
            if ($line -cne $include) { [void]$content.Append("$line`n") }
        }
    }
    Write-LabFile $config $content.ToString() $LabBytes
}

$INSTALL = @'
set -e
umask 077
mkdir -p ~/.ssh
file="$HOME/.ssh/authorized_keys"
touch "$file"
IFS= read -r k || [ -n "$k" ]
if LC_ALL=C grep -a -qxF -e "$k" "$file"; then
    exit 0
else
    [ "$?" -eq 1 ] || exit 1
fi
if [ -s "$file" ]; then
    last=$(tail -c 1 "$file")
    [ -z "$last" ] || printf '\n' >> "$file"
fi
printf '%s\n' "$k" >> "$file"
'@

$REMOVE = @'
set -e
umask 077
IFS= read -r k || [ -n "$k" ]
file="$HOME/.ssh/authorized_keys"
[ -f "$file" ] || exit 0
tmp=$(mktemp "$file.XXXXXX")
trap 'rm -f "$tmp"' EXIT
LC_ALL=C grep -a -vxF -e "$k" "$file" > "$tmp" || [ "$?" -eq 1 ]
chmod 600 "$tmp"
mv "$tmp" "$file"
'@

function Find-LabKeys($Fqdn, $File) {
    if ($File -and [IO.File]::Exists($File)) {
        $result = Invoke-LabSsh -Keygen -Arguments @('-F',$Fqdn,'-f',$File)
        if ($result.Code -eq 0) { $result.Output -split '\r?\n' | Where-Object { $_ -and !$_.StartsWith('#') } }
    }
}

function Test-LabKnown($Fqdn, $Known) {
    if (Find-LabKeys $Fqdn $Known) { return $true }
    if ($env:ProgramData) { return [bool](Find-LabKeys $Fqdn "$env:ProgramData/ssh/ssh_known_hosts".Replace('\','/')) }
    return $false
}

function Save-LabKeys($Known, $Success) {
    $lines = [Collections.Generic.List[string]]::new()
    if ([IO.File]::Exists($Known)) { foreach ($line in Read-LabLines $Known) { $lines.Add($line) } }
    $changed = $false
    foreach ($entry in $Success) {
        foreach ($line in $entry.Keys) {
            if (!$lines.Contains($line)) { $lines.Add($line); $changed = $true }
        }
    }
    if ($changed) { Write-LabFile $Known (($lines -join "`n") + "`n") $LabBytes }
}

function Invoke-LabHosts($Hosts, $Directory, $Published, $Action, $User, $Key, $PublicKey) {
    $known = "$Directory/known_hosts"
    $base = @('-F','none','-o','ConnectTimeout=10')
    $pending = [Collections.Generic.List[object]]::new()
    $success = [Collections.Generic.List[object]]::new()
    $status = 0
    foreach ($item in $Hosts) {
        $fqdn = $item.Fqdn
        $keys = @(Find-LabKeys $fqdn $Published)
        $options = $base + @('-o','StrictHostKeyChecking=yes')
        if ($keys.Count) {
            $options += @('-o',"UserKnownHostsFile=`"$Published`"",'-o','GlobalKnownHostsFile=none')
        } elseif (!(Test-LabKnown $fqdn $known)) {
            [Console]::Error.WriteLine((Get-LabText "${fqdn}: check the fingerprint with the administrator" "$fqdn 請向管理員核對指紋"))
            $check = Invoke-LabSsh -ShowError -Arguments ($base + @('-o','StrictHostKeyChecking=ask','-o','PreferredAuthentications=none',"$User@$fqdn",'true'))
            if ($check.Diagnostic.Contains('Host key verification failed') -or !(Test-LabKnown $fqdn $known)) {
                [Console]::Error.WriteLine((Get-LabText "Failed: $fqdn. The host fingerprint was not confirmed" "失敗 $fqdn，沒有確認主機指紋"))
                $status = 3
                continue
            }
        }
        $entry = [pscustomobject]@{ Fqdn = $fqdn; Keys = $keys; Options = $options }
        if ($Action -eq 'setup') {
            $probe = Invoke-LabSsh -Arguments ($options + @('-o','BatchMode=yes','-o','IdentitiesOnly=yes',
                '-o',"IdentityFile=`"$Key`"",'-o','PreferredAuthentications=publickey',"$User@$fqdn",'true'))
            if ($probe.Code -eq 0) {
                Write-Host (Get-LabText "Configured $fqdn" "已設定 $fqdn")
                $success.Add($entry)
                continue
            }
            if ($probe.Diagnostic.Contains('Host key verification failed')) {
                [Console]::Error.WriteLine((Get-LabText "Host key mismatch: $fqdn. Contact the administrator" "主機金鑰不符 $fqdn，請找管理員"))
                $status = 3
                continue
            }
        }
        $pending.Add($entry)
    }

    $remote = $REMOVE
    if ($Action -eq 'setup') { $remote = $INSTALL }
    $remote = $remote.Replace("`r`n","`n")
    $authenticated = $false
    $password = $work = $askpass = $null
    try {
        if ($pending.Count) { $password = Get-LabPassword }
        if ($password) {
            $work = "$Directory/lab.$([guid]::NewGuid().ToString('N'))"
            [void][IO.Directory]::CreateDirectory($work)
            $askpass = "$work/askpass.cmd"
            $command = '@"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); [Console]::WriteLine($env:LAB_SSH_PASSWORD)"'
            [IO.File]::WriteAllText($askpass, "$command`r`n", [Text.Encoding]::ASCII)
        }
        foreach ($entry in $pending) {
            $fqdn = $entry.Fqdn
            $options = $entry.Options + @('-o','PreferredAuthentications=password','-o','KbdInteractiveAuthentication=no',
                '-o','PubkeyAuthentication=no','-o','NumberOfPasswordPrompts=1',"$User@$fqdn",$remote)
            $login = Invoke-LabSsh -Arguments $options -InputText "$PublicKey`n" -Password $password -Askpass $askpass -Interactive:(!$password) -ShowError
            $denied = [regex]::Escape("$User@${fqdn}: Permission denied (") + '|Too many authentication failures'
            if ($login.Code -eq 0) {
                $authenticated = $true
                $success.Add($entry)
            } elseif ($password -and !$authenticated -and $login.Diagnostic -match $denied) {
                throw (Get-LabText 'Wrong password or the account has no access. Stopped without trying other hosts' '登入密碼錯誤或帳號沒有權限，已停止，沒有再試其他主機')
            } else {
                if ($login.Diagnostic.Contains('Host key verification failed')) {
                    [Console]::Error.WriteLine((Get-LabText "Host key mismatch: $fqdn. Contact the administrator" "主機金鑰不符 $fqdn，請找管理員"))
                } else {
                    [Console]::Error.WriteLine((Get-LabText "Failed: $fqdn" "失敗 $fqdn"))
                }
                $status = 3
            }
        }
    } finally {
        if ($password) { $password.Dispose() }
        if ($work -and [IO.Directory]::Exists($work)) { [IO.Directory]::Delete($work, $true) }
    }
    if ($Action -eq 'setup' -and $success.Count) { Save-LabKeys $known $success }
    return $status
}

function Invoke-LabSetup {
    param(
        [string]$Action = 'setup',
        [string]$User,
        [string]$Guide = "$PSScriptRoot/README.md",
        [string]$Key,
        [string]$New,
        [switch]$Yes,
        [switch]$Help
    )
    $ErrorActionPreference = 'Stop'
    if ($Help -or $Action -notin 'setup','remove') {
        Write-Host (Get-LabText @'
Usage
  .\user-ssh-key.ps1
  .\user-ssh-key.ps1 setup [-User NAME] [-Guide FILE] [-Key PATH | -New PATH] [-Yes] [--lang en|zh]
  .\user-ssh-key.ps1 remove [-User NAME] [-Guide FILE] [-Key PATH] [-Yes] [--lang en|zh]

  setup        Install the public key and update the local SSH config. This is the default
  remove       Remove the remote public key and local connection settings for each host in the guide. Local keys are kept
  -User NAME   SSH login account. If omitted, use the only configured account or ask
  -Guide FILE  Path to the connection guide. Default: README.md next to this script
  -Key PATH    Path to an existing private key. Only PATH.pub is sent
  -New PATH    Create a new ed25519 key
  --lang en|zh English or Traditional Chinese (default: system language)
  -Yes         Skip confirmation. Requires -User and a key path

setup reuses, selects or creates a key automatically. Without a key option, remove only uses the single key configured for this guide. The exit code is 3 if any host fails.
'@ @'
用法
  .\user-ssh-key.ps1
  .\user-ssh-key.ps1 setup [-User NAME] [-Guide FILE] [-Key PATH | -New PATH] [-Yes] [--lang en|zh]
  .\user-ssh-key.ps1 remove [-User NAME] [-Guide FILE] [-Key PATH] [-Yes] [--lang en|zh]

  setup        安裝公鑰並更新本機 SSH 設定，不帶參數時預設執行 setup
  remove       移除說明中各主機的遠端公鑰與本機連線設定，保留本機金鑰
  -User NAME   SSH 登入帳號，省略時沿用唯一的設定帳號，否則詢問
  -Guide FILE  連線說明路徑，預設讀取腳本同目錄的 README.md
  -Key PATH    既有私鑰路徑，只傳送 PATH.pub
  -New PATH    建立新的 ed25519 金鑰
  --lang en|zh 英文或繁體中文，預設跟系統語言相同，其他語言用英文
  -Yes         略過確認，須指定 -User 和金鑰路徑

setup 自動沿用、選擇或建立金鑰。remove 未指定金鑰時只沿用本說明的唯一設定。有主機失敗時結束碼為 3。
'@)
        if ($Help) { return 0 }
        return 1
    }
    if ($Key -and $New) { throw (Get-LabText 'Specify only one key' '只能指定一把金鑰') }
    $Guide = Resolve-LabPath $Guide
    if (![IO.File]::Exists($Guide)) { throw (Get-LabText "Connection guide not found: $Guide. Download the whole folder from the NAS" "找不到連線說明 $Guide，請從 NAS 下載整個資料夾") }
    if ($Yes -and !$User) { throw (Get-LabText '-Yes requires -User' '-Yes 需要 -User') }
    if ($Action -eq 'remove' -and $New) { throw (Get-LabText 'remove requires -Key' 'remove 需要 -Key') }
    if ($Yes -and !$Key -and !$New) { throw (Get-LabText '-Yes requires -Key or -New' '-Yes 需要 -Key 或 -New') }
    $hosts = @(Get-LabHosts $Guide)
    if (!$hosts.Count) { throw (Get-LabText 'No hosts found in the 完整名稱 (full name) column' '在完整名稱欄找不到主機') }
    $published = Resolve-LabPath (Join-Path ([IO.Path]::GetDirectoryName($Guide)) 'known_hosts')
    $invalid = '[\p{Cc}''"%$]'
    if (![IO.File]::Exists($published) -or ([IO.File]::GetAttributes($published) -band [IO.FileAttributes]::ReparsePoint)) {
        $published = ''
    } elseif ($published -match $invalid) { throw (Get-LabText 'The known_hosts path contains unsupported characters' 'known_hosts 路徑含不支援的字元') }
    $directory = Resolve-LabPath "$env:USERPROFILE/.ssh"
    $lab = "$directory/config.d/lab-hosts.conf"
    $lines = @()
    if ([IO.File]::Exists($lab)) { $lines = [IO.File]::ReadAllLines($lab, $LabUtf8) }
    if (!$User) { $User = Get-LabValue $lines $hosts User $Action }
    if (!$User) {
        $login = [Environment]::UserName
        $User = Read-Host (Get-LabText "SSH login account [$login]" "SSH 登入帳號 [$login]")
        if (!$User) { $User = $login }
    }
    if ($User -cnotmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]*\z') { throw (Get-LabText 'Specify a valid -User' '請指定有效的 -User') }
    $create = [bool]$New
    if ($create) { $Key = $New }
    if (!$Key) { $create, $Key = Select-LabKey $directory $lines $hosts $Action }
    if ($Key -match $invalid) { throw (Get-LabText 'The key path contains unsupported characters' '金鑰路徑含不支援的字元') }
    $Key = Resolve-LabPath $Key
    if ($Key -match $invalid) { throw (Get-LabText 'The key path contains unsupported characters' '金鑰路徑含不支援的字元') }
    if ($create) {
        if ((Test-Path -LiteralPath $Key) -or (Test-Path -LiteralPath "$Key.pub")) { throw (Get-LabText "Key already exists: $Key" "金鑰已存在:$Key") }
    } elseif (![IO.File]::Exists("$Key.pub")) { throw (Get-LabText "Public key not found: $Key.pub" "找不到公鑰:$Key.pub") }
    if (!$Yes) {
        foreach ($entry in $hosts) { Write-Host "$($entry.Short) $($entry.Fqdn)" }
        $answer = Read-Host (Get-LabText "Run $Action on the hosts above ($User, $Key.pub)? [y/N]" "確定對以上主機執行 $Action ($User, $Key.pub)？[y/N]")
        if ($answer -cnotin 'y','Y','yes') { return 1 }
    }
    [void][IO.Directory]::CreateDirectory($directory)
    if ($create) {
        & (Get-LabProgram ssh-keygen) -t ed25519 -f $Key | Out-Host
        if ($LASTEXITCODE) { throw (Get-LabText 'Could not create the key' '建立金鑰失敗') }
    }
    $public = [IO.File]::ReadAllLines("$Key.pub", $LabUtf8)
    if ($public.Length -ne 1 -or $public[0] -cmatch 'PRIVATE KEY' -or
        $public[0] -cnotmatch '^(ssh-[a-z0-9-]+|ecdsa-sha2-[a-z0-9-]+|sk-[a-z0-9@.-]+) [A-Za-z0-9+/=]+( .*)?$') {
        throw (Get-LabText "Invalid public key: $Key.pub" "公鑰格式錯誤:$Key.pub")
    }
    $status = Invoke-LabHosts $hosts $directory $published $Action $User $Key $public[0]
    Write-LabConfig $directory $lines $hosts $Action $User $Key
    if ($Action -eq 'setup' -and !$status) { Write-Host (Get-LabText 'Done. Connect with ssh <short name>' '完成，之後用 ssh <短名稱> 連線') }
    return $status
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        [void]$PSBoundParameters.Remove('Rest')
        $PSBoundParameters['Action'] = $Action
        exit (Invoke-LabSetup @PSBoundParameters)
    } catch {
        [Console]::Error.WriteLine((Get-LabText "Error: $_" "錯誤:$_"))
        exit 1
    }
}
