Describe 'user-ssh-key' {
    BeforeAll {
        $source = (Resolve-Path "$PSScriptRoot/../user-ssh-key.ps1").Path
        . $source --lang zh
        $originalPath = $env:PATH
        $originalProfile = $env:USERPROFILE
        $bin = "$TestDrive/bin"
        [void][IO.Directory]::CreateDirectory($bin)
        if ($env:OS -eq 'Windows_NT') {
            Add-Type -OutputAssembly "$bin/ssh.exe" -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
using System.Linq;
class Fake {
    static string Env(string name) { return Environment.GetEnvironmentVariable(name); }
    static int Main(string[] args) {
        if (Environment.GetCommandLineArgs()[0].EndsWith("keygen.exe")) {
            if (args[0] == "-t") {
                File.WriteAllText(args[3], "private");
                File.WriteAllText(args[3]+".pub", "ssh-ed25519 AAAA new");
                return 0;
            }
            foreach (string line in File.ReadAllLines(args[3])) {
                if (line.StartsWith(args[1]+" ",StringComparison.OrdinalIgnoreCase)) {
                    Console.WriteLine(line);
                    return 0;
                }
            }
            return 1;
        }
        if (args[0] == "-V") {
            Console.Error.WriteLine("OpenSSH_for_Windows_"+Env("LAB_VERSION")+"p1");
            return 0;
        }
        string root = Env("USERPROFILE")+"/";
        string target = args[args.Length-2];
        File.AppendAllText(root+"calls",string.Join("|",args)+"\n");
        string mode = Env("LAB_MODE");
        if (mode == "changed") { Console.Error.WriteLine("Host key verification failed."); return 255; }
        if (args.Contains("BatchMode=yes")) return mode == "ready" ? 0 : 255;
        string ask = Env("SSH_ASKPASS");
        if (ask != null) {
            File.Copy(ask,root+"helper",true);
            if (Env("LAB_SSH_PASSWORD") != "test-secret" || Env("DISPLAY") != "x" || Env("SSH_ASKPASS_REQUIRE") != "force") return 2;
        }
        File.AppendAllText(root+"login",target+" "+(ask == null ? "interactive" : "shared")+"\n");
        using (var file = File.Create(root+"stdin")) Console.OpenStandardInput().CopyTo(file);
        if (mode == "denied" || (mode == "second" && target.Contains("@b."))) {
            Console.Error.WriteLine(target.ToLowerInvariant()+": Permission denied (password).");
            return 255;
        }
        return 0;
    }
}
'@
            Copy-Item "$bin/ssh.exe" "$bin/ssh-keygen.exe"
        } else {
            Write-LabFile "$bin/ssh-keygen" @'
#!/bin/bash
if [[ $1 == -t ]]; then
    [[ $2 == ed25519 && $3 == -f ]] || exit 2
    echo private > "$4"
    echo "ssh-ed25519 AAAA new" > "$4.pub"
    exit
fi
grep -iF "$2 " "$4"
'@
            Write-LabFile "$bin/ssh" @'
#!/bin/bash
if [[ $1 == -V ]]; then
    echo "OpenSSH_for_Windows_$LAB_VERSION"p1 >&2
    exit
fi
cd "$USERPROFILE" || exit 2
IFS='|'
echo "$*" >> calls
for arg; do
    [[ $arg == *@*.org ]] && target=$arg
done
if [[ $LAB_MODE == changed ]]; then echo 'Host key verification failed.' >&2; exit 255; fi
if [[ "$*" == *BatchMode=yes* ]]; then
    [[ $LAB_MODE == ready ]] && exit 0
    exit 255
fi
kind=interactive
if [[ -n $SSH_ASKPASS ]]; then
    cp "$SSH_ASKPASS" helper || exit 2
    [[ $LAB_SSH_PASSWORD == test-secret && $DISPLAY == x && $SSH_ASKPASS_REQUIRE == force ]] || exit 2
    kind=shared
fi
echo "$target $kind" >> login
cat > stdin
if [[ $LAB_MODE == denied || ( $LAB_MODE == second && $target == *@b.* ) ]]; then
    echo "${target,,}: Permission denied (password)." >&2
    exit 255
fi
'@
            chmod +x "$bin/ssh" "$bin/ssh-keygen"
        }
        $env:PATH = $bin + [IO.Path]::PathSeparator + $originalPath
    }

    AfterAll {
        $env:PATH = $originalPath
        $env:USERPROFILE = $originalProfile
        $env:LAB_MODE = $env:LAB_VERSION = $null
    }

    BeforeEach {
        $root = "$TestDrive/user space $([guid]::NewGuid())".Replace('\','/')
        $env:USERPROFILE = $root
        $env:LAB_MODE = 'normal'
        $env:LAB_VERSION = '9.5'
        $dir = "$root/.ssh"
        $lab = "$dir/config.d/lab-hosts.conf"
        $guide = "$root/README.md"
        $key = "$dir/key one"
        [void][IO.Directory]::CreateDirectory($dir)
        Write-LabFile $guide @'
| 短名稱 | 其他 | 完整名稱 |
| --- | --- | --- |
| `a` | `ignore.org` | `a.example.org` |
| b | xx | `b.example.org` |
| copy | xx | `A.example.org` |
| -bad | xx | `bad.example.org` |

| skip | xx | `skip.example.org` |
'@
        Write-LabFile "$root/known_hosts" "a.example.org ssh-ed25519 AAAA`nb.example.org ssh-ed25519 BBBB`n"
        Write-LabFile $key 'private'
        Write-LabFile "$key.pub" 'ssh-ed25519 AAAA 測試'
        $login = 'demo'
        $entries = 'a.example.org','b.example.org'
        $params = @{ Guide = $guide; User = $login; Key = $key; Yes = $true }
        function Write-OldConfig {
            $content = foreach ($short in 'A','b') {
                "Host $short $short.old.example.org`n    HostName $short.old.example.org`n    User demo`n    IdentityFile `"$key`"`n    IdentitiesOnly yes`n`n"
            }
            [void][IO.Directory]::CreateDirectory("$dir/config.d")
            Write-LabFile $lab (($content -join '') + "Host other c.example.org`n    IdentityFile `"$key-other`"`n")
        }
        Mock Test-ManagedComputer { $false }
        Mock Read-LabPassword { ConvertTo-SecureString 'test-secret' -AsPlainText -Force }
        Mock Read-Host { 'y' }
        Mock Get-LabProgram { if ($env:OS -eq 'Windows_NT') { "$bin/$Name.exe" } else { "$bin/$Name" } }
    }

    It '只取完整名稱欄，忽略大小寫重複與無效列' {
        $entries = @(Get-LabHosts $guide)
        $entries.Short -join ',' | Should -BeExactly 'a,b'
        $entries.Fqdn -join ',' | Should -BeExactly 'a.example.org,b.example.org'
    }

    It '唯一配對自動選取，重跑沿用帳號和已設定金鑰，每次只確認一次' {
        $env:LAB_MODE = 'ready'
        Invoke-LabSetup -Guide $guide -User demo | Should -Be 0
        Write-LabFile "$dir/other" 'private'
        Write-LabFile "$dir/other.pub" 'ssh-ed25519 AAAA'
        Invoke-LabSetup -Guide $guide | Should -Be 0
        Should -Invoke Read-Host -Times 2 -Exactly
        Should -Invoke Read-LabPassword -Times 0 -Exactly
        [IO.File]::ReadAllText($lab) | Should -Match ([regex]::Escape("User demo`n    IdentityFile `"$key`""))
        "$root/login" | Should -Not -Exist
        [IO.File]::ReadAllLines("$root/calls").Count | Should -Be 4
    }

    It '無配對時建立預設金鑰且不覆寫既有檔案' {
        Remove-Item -LiteralPath $key
        Invoke-LabSetup -Guide $guide -User demo | Should -Be 0
        "$dir/id_ed25519.pub" | Should -Exist
        { Invoke-LabSetup -Guide $guide -User demo -New "$dir/id_ed25519" -Yes } | Should -Throw '*已存在*'
    }

    It '略過確認須明確指定帳號與金鑰，拒絕多行公鑰' {
        { Invoke-LabSetup -Guide $guide -Yes -Key $key } | Should -Throw '*-User*'
        { Invoke-LabSetup -Guide $guide -Yes -User demo } | Should -Throw '*-Key*'
        Write-LabFile "$key.pub" "ssh-ed25519 AAAA`nother"
        { Invoke-LabSetup @params } | Should -Throw '*公鑰格式*'
        "$root/calls" | Should -Not -Exist
    }

    It '嚴格驗證發佈檔，兩台共用一次密碼，只傳公鑰，不留密碼' {
        Invoke-LabSetup @params | Should -Be 0
        Should -Invoke Read-LabPassword -Times 1 -Exactly
        $calls = [IO.File]::ReadAllText("$root/calls")
        [regex]::Matches($calls,'-F\|none\|-o\|ConnectTimeout=10\|-o\|StrictHostKeyChecking=yes').Count | Should -Be 4
        $calls.Contains("UserKnownHostsFile=`"$root/known_hosts`"|-o|GlobalKnownHostsFile=none") | Should -BeTrue
        $calls.Contains("IdentityFile=`"$key`"") | Should -BeTrue
        $calls.Contains($INSTALL.Replace("`r`n","`n")) | Should -BeTrue
        [IO.File]::ReadAllText("$root/login") | Should -Be "$login@$($entries[0]) shared`n$login@$($entries[1]) shared`n"
        [BitConverter]::ToString([IO.File]::ReadAllBytes("$root/stdin")) | Should -Be ([BitConverter]::ToString($LabUtf8.GetBytes("ssh-ed25519 AAAA 測試`n")))
        [IO.File]::ReadAllText("$root/helper") | Should -Match ([regex]::Escape('@"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile') + '.*LAB_SSH_PASSWORD')
        [IO.Directory]::GetDirectories($dir,'lab.*').Count | Should -Be 0
        foreach ($file in [IO.Directory]::GetFiles($root,'*','AllDirectories')) {
            [IO.File]::ReadAllText($file) | Should -Not -Match 'test-secret'
        }
    }

    It '首次拒絕共用密碼時立即停止' {
        $env:LAB_MODE = 'denied'
        { Invoke-LabSetup @params } | Should -Throw '*沒有再試其他主機*'
        [IO.File]::ReadAllLines("$root/login").Count | Should -Be 1
        $lab | Should -Not -Exist
        [IO.Directory]::GetDirectories($dir,'lab.*').Count | Should -Be 0
    }

    It '完整名稱含大寫而 ssh 回報小寫時，仍在第一台停止' {
        $env:LAB_MODE = 'denied'
        Write-LabFile $guide ('短名稱|完整名稱' + "`n" + 'a|`A.Example.org`' + "`n" + 'b|`B.Example.org`')
        { Invoke-LabSetup @params } | Should -Throw '*沒有再試其他主機*'
        [IO.File]::ReadAllLines("$root/login").Count | Should -Be 1
    }

    It '路徑含錢號時拒絕，避免被 ssh 展開' {
        Write-LabFile "$dir/a`$b.pub" 'ssh-ed25519 AAAA'
        $params.Key = "$dir/a`$b"
        { Invoke-LabSetup @params } | Should -Throw '*不支援的字元*'
        "$root/calls" | Should -Not -Exist
    }

    It '已有密碼登入成功後拒絕只算單台失敗' {
        $env:LAB_MODE = 'second'
        Invoke-LabSetup @params | Should -Be 3
        [IO.File]::ReadAllLines("$dir/known_hosts").Count | Should -Be 1
    }

    It '主機金鑰不符時不送密碼' {
        $env:LAB_MODE = 'changed'
        Invoke-LabSetup @params | Should -Be 3
        Should -Invoke Read-LabPassword -Times 0 -Exactly
        "$root/login" | Should -Not -Exist
        "$dir/known_hosts" | Should -Not -Exist
    }

    It '沒有發佈檔又沒確認指紋時算失敗，不問密碼' {
        Remove-Item -LiteralPath "$root/known_hosts"
        Invoke-LabSetup @params | Should -Be 3
        Should -Invoke Read-LabPassword -Times 0 -Exactly
        [IO.File]::ReadAllText("$root/calls") | Should -Match 'StrictHostKeyChecking=ask'
    }

    It '發佈檔含中文註解時只加入一次且位元組不變' {
        $line = 'a.example.org ssh-ed25519 AAAA 主機'
        Write-LabFile "$root/known_hosts" "$line`n"
        Write-LabFile $guide ('短名稱|完整名稱' + "`n" + 'a|`a.example.org`')
        Invoke-LabSetup @params | Should -Be 0
        Invoke-LabSetup @params | Should -Be 0
        [IO.File]::ReadAllText("$dir/known_hosts") | Should -BeExactly "$line`n"
    }

    It '受管理電腦由 SSH 逐台詢問' {
        Mock Test-ManagedComputer { $true }
        $env:LAB_MODE = 'denied'
        Invoke-LabSetup @params | Should -Be 3
        Should -Invoke Read-LabPassword -Times 0 -Exactly
        "$root/helper" | Should -Not -Exist
        [IO.File]::ReadAllText("$root/login") | Should -Be "$login@$($entries[0]) interactive`n$login@$($entries[1]) interactive`n"
    }

    It '舊版 OpenSSH 不使用共用密碼' {
        $env:LAB_VERSION = '8.5'
        Invoke-LabSetup @params | Should -Be 0
        Should -Invoke Read-LabPassword -Times 0 -Exactly
        "$root/helper" | Should -Not -Exist
    }

    It '依完整名稱替換群組，重跑不變，移除只影響這份說明' {
        [IO.File]::WriteAllText("$dir/config","Host old`r`n",[Text.UTF8Encoding]::new($true))
        Invoke-LabSetup @params | Should -Be 0
        Write-LabFile $guide ('短名稱|完整名稱' + "`n" + 'new|`B.example.org`')
        Invoke-LabSetup @params | Should -Be 0
        $files = @($lab,"$dir/config","$dir/known_hosts")
        $before = foreach ($file in $files) {
            $data = $LabUtf8.GetString([IO.File]::ReadAllBytes($file))
            $data | Should -Not -Match '[\uFEFF\r]'
            $data
        }
        $before[0] | Should -Match 'Host a a.example.org'
        $before[0] | Should -Match 'Host new B.example.org'
        $before[0] | Should -Not -Match 'Host b '
        $before[1] | Should -Be "Include config.d/*.conf`nHost old`n"
        Invoke-LabSetup @params | Should -Be 0
        for ($i = 0; $i -lt $files.Count; $i++) {
            [IO.File]::ReadAllText($files[$i]) | Should -BeExactly $before[$i]
        }
        Invoke-LabSetup -Action remove -Guide $guide | Should -Be 0
        [IO.File]::ReadAllText($lab) | Should -Match 'Host a a.example.org'
        [IO.File]::ReadAllText($lab) | Should -Not -Match 'b.example.org'
        [IO.File]::ReadAllText("$root/calls").Contains($REMOVE.Replace("`r`n","`n")) | Should -BeTrue
        $key | Should -Exist
    }

    It '完整名稱改過後重跑 setup，以短名稱取代舊區塊' {
        Write-OldConfig
        Invoke-LabSetup @params | Should -Be 0
        $text = [IO.File]::ReadAllText($lab)
        $text | Should -Not -Match '\.old\.example\.org'
        [regex]::Matches($text,'(?m)^Host ').Count | Should -Be 3
        $text | Should -Match '(?m)^Host other c\.example\.org$'
    }

    It '完整名稱改過後 remove 沿用舊區塊的金鑰並清掉舊區塊' {
        Write-OldConfig
        Invoke-LabSetup -Action remove -Guide $guide -Yes -User demo -Key $key | Should -Be 0
        [IO.File]::ReadAllText($lab) | Should -Not -Match '\.old\.example\.org'
        Write-OldConfig
        Mock Read-Host { 'y' }
        Invoke-LabSetup -Action remove -Guide $guide | Should -Be 0
        $text = [IO.File]::ReadAllText($lab)
        $text | Should -Not -Match '\.old\.example\.org'
        $text | Should -Match '(?m)^Host other c\.example\.org$'
    }

    It '既有設定與主機紀錄含非 UTF-8 位元組時原樣保留' {
        $old = [byte[]](0x23,0xA4,0xA4,0xA4,0xE5,0x0A)
        [IO.File]::WriteAllBytes("$dir/config",$old)
        [IO.File]::WriteAllBytes("$dir/known_hosts",$old)
        Invoke-LabSetup @params | Should -Be 0
        foreach ($name in 'config','known_hosts') {
            [BitConverter]::ToString([IO.File]::ReadAllBytes("$dir/$name")) | Should -Match '23-A4-A4-A4-E5-0A'
        }
    }

    It '引號前與結尾的反斜線正確跳脫' {
        ConvertTo-LabArgument 'a\"b\' | Should -BeExactly '"a\\\"b\\"'
        ConvertTo-LabArgument '' | Should -BeExactly '""'
    }

    It '沒給 --lang 時系統語言 <Culture> 用 <Expected>' -ForEach @(
        @{ Culture = 'zh-TW'; Expected = '用法' }
        @{ Culture = 'zh-Hans-CN'; Expected = '用法' }
        @{ Culture = 'en-US'; Expected = 'Usage' }
        @{ Culture = 'ja-JP'; Expected = 'Usage' }
    ) {
        Mock Get-UICulture { [pscustomobject]@{ Name = $Culture } }
        & $source -Help *>&1 | Out-String | Should -Match "^$Expected"
    }

    It '不認得的參數 <Bad> 停止' -ForEach @(
        @{ Bad = @('--lang') }, @{ Bad = @('--lang', 'fr') }, @{ Bad = @('setup', '--lang') }, @{ Bad = @('setup', 'extra') }
        @{ Bad = @('--lang', 'en', 'remove') }, @{ Bad = @('remove', '') }
    ) {
        { & $source @Bad -Help *>&1 | Out-Null } | Should -Throw '*--lang en|zh*'
    }

    It '多餘參數不能當成動作，空白動作只顯示用法' {
        { & $source -Rest remove -Guide $guide -User demo -Key $key -Yes *>&1 | Out-Null } | Should -Throw '*--lang en|zh*'
        & $source -Action '' -Guide $guide -User demo -Key $key -Yes --lang en *>&1 | Out-String | Should -Match '^Usage'
        $LASTEXITCODE | Should -Be 1
        "$root/calls" | Should -Not -Exist
    }

    It '用 -File 執行時 <Arguments> 接受 --lang，並保留動作' -ForEach @(
        @{ Arguments = @('--lang', 'en'); Expected = 'Connection guide not found' }
        @{ Arguments = @('--lang', 'zh'); Expected = '找不到連線說明' }
        @{ Arguments = @('setup', '-User', 'demo', '-New', '~/.ssh/key one', '-Yes', '--lang', 'en'); HasGuide = $true; Expected = 'Error: Key already exists' }
        @{ Arguments = @('remove', '-New', 'x', '--lang', 'en'); HasGuide = $true; Expected = 'Error: remove requires -Key' }
        @{ Arguments = @('remove', '-New', 'x', '--lang', 'zh'); HasGuide = $true; Expected = '錯誤:remove 需要 -Key' }
    ) {
        $shell = (Get-Process -Id $PID).Path
        $path = "$root/none.md"
        if ($HasGuide) { $path = "$root/README.md" }
        $previous = [Console]::OutputEncoding
        try {
            [Console]::OutputEncoding = $LabUtf8
            $ErrorActionPreference = 'Continue'
            $text = & $shell -NoProfile -ExecutionPolicy Bypass -File $source -Guide $path @Arguments 2>&1 | Out-String
        } finally {
            [Console]::OutputEncoding = $previous
        }
        $LASTEXITCODE | Should -Be 1
        $text | Should -Match ([regex]::Escape($Expected))
    }

    It '英文模式的錯誤與提示沒有中文' {
        $LabLang = 'en'
        { Invoke-LabSetup -Guide $guide -User demo -Action remove } | Should -Throw 'remove requires -Key'
        { Invoke-LabSetup -Guide $guide -User demo -Yes -New $key } | Should -Throw 'Key already exists*'
        $env:LAB_MODE = 'denied'
        { Invoke-LabSetup @params } | Should -Throw 'Wrong password or the account has no access*'
        $env:LAB_MODE = 'ready'
        $text = Invoke-LabSetup -Guide $guide -User demo -Key $key *>&1 | Out-String
        $text | Should -Match 'Configured a.example.org'
        $text | Should -Not -Match '[\u4e00-\u9fff]'
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like 'Run setup on the hosts above*' }
    }

    It '每句中文訊息都有英文' {
        $tokens = $errors = $null
        $tree = [Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
        $texts = @($tree.FindAll({ param($node)
            ($node -is [Management.Automation.Language.StringConstantExpressionAst] -or
             $node -is [Management.Automation.Language.ExpandableStringExpressionAst]) -and
            $node.Value.Replace('完整名稱','') -match '[\u4e00-\u9fff]' }, $true))
        $texts.Count | Should -BeGreaterThan 20
        foreach ($text in $texts) {
            $parent = $text.Parent
            $parent -is [Management.Automation.Language.CommandAst] -and $parent.GetCommandName() -eq 'Get-LabText' -and
                $parent.CommandElements.Count -eq 3 -and $parent.CommandElements[2] -eq $text | Should -BeTrue -Because $text.Value
            $parent.CommandElements[1].Value.Replace('完整名稱','') | Should -Not -Match '[\u4e00-\u9fff]'
        }
    }

    It '腳本有 BOM 且沒有註解' {
        [BitConverter]::ToString([IO.File]::ReadAllBytes($source),0,3) | Should -Be 'EF-BB-BF'
        $tokens = $errors = $null
        [void][Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
        $errors.Count | Should -Be 0
        @($tokens | Where-Object Kind -eq Comment).Count | Should -Be 0
    }

    It 'Windows PowerShell 5.1 能剖析腳本' -Skip:($env:OS -ne 'Windows_NT') {
        $env:LAB_SOURCE = $source
        powershell.exe -NoProfile -Command {
            $tokens = $errors = $null
            [void][Management.Automation.Language.Parser]::ParseFile($env:LAB_SOURCE,[ref]$tokens,[ref]$errors)
            if ($errors.Count -or $PSVersionTable.PSVersion.ToString(2) -ne '5.1') { exit 1 }
            exit 0
        }
        $LASTEXITCODE | Should -Be 0
    }
}

Describe 'Windows 管理狀態' -Skip:($env:OS -ne 'Windows_NT') {
    BeforeAll {
        . "$PSScriptRoot/../user-ssh-key.ps1" --lang zh
    }

    It '加入網域時停用共用密碼' {
        Mock Get-CimInstance { [pscustomobject]@{ PartOfDomain = $true } }
        Test-ManagedComputer | Should -BeTrue
    }

    It '雲端加入資訊有子機碼時停用共用密碼' {
        Mock Get-CimInstance { [pscustomobject]@{ PartOfDomain = $false } }
        Mock Test-Path { $true } -ParameterFilter { $LiteralPath -like '*\CloudDomainJoin\JoinInfo' }
        Mock Get-ChildItem { 'device' } -ParameterFilter { $LiteralPath -like '*\CloudDomainJoin\JoinInfo' }
        Test-ManagedComputer | Should -BeTrue
        Should -Invoke Get-ChildItem -Times 1 -Exactly -ParameterFilter { $LiteralPath -like '*\CloudDomainJoin\JoinInfo' }
    }

    It '查詢失敗時停用共用密碼' {
        Mock Get-CimInstance { throw '查詢失敗' }
        Test-ManagedComputer | Should -BeTrue
    }
}
