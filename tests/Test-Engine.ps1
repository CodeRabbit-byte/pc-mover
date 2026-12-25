# Runs a full save and restore between two pretend PCs in a temp folder.
# The only real registry key it writes is HKCU\Software\PCMoverTest, which it deletes at the end.
# -CopyPackageTo keeps the pretend backup, for check_package.py.
param([string]$CopyPackageTo)
$ErrorActionPreference = 'Stop'
$app = Join-Path (Split-Path $PSScriptRoot) 'app'
$box = Join-Path $env:TEMP ("pcmover-test-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$script:bad = 0; $script:n = 0
function Check($What, $Cond) { $script:n++; if ($Cond) { "  ok    $What" } else { $script:bad++; "  FAIL  $What" } }
function Put($Path, $Text) { [PCMover.Disk]::MakeDir((Split-Path $Path)); [IO.File]::WriteAllText($Path, $Text) }
function Roots($Name) {
    $h = "$box\$Name\Users\$Name"
    $r = @{ HOME = $h; DESKTOP = "$h\Desktop"; DOCUMENTS = "$h\Documents"; PICTURES = "$h\Pictures"; MUSIC = "$h\Music"; VIDEOS = "$h\Videos"; DOWNLOADS = "$h\Downloads"; APPDATA = "$h\AppData\Roaming"; LOCALAPPDATA = "$h\AppData\Local"; ONEDRIVE = $null; SYSTEMDRIVE = "$box\$Name" }
    foreach ($v in $r.Values) { if ($v) { [void](New-Item -ItemType Directory -Force $v) } }
    $r
}
Import-Module "$app\Engine.psm1" -Force
$mod = Get-Module Engine
$sync = New-PMSync; Set-PMSync $sync
try {
    $old = Roots 'old'; $new = Roots 'new'

    'Helpers'
    $cn = -join [char[]](0x5BB6, 0x5EAD)
    $t = "Name          Id        Version  Available  Source`n" + ('-' * 50) + "`nOffice $cn   ARP\X\Y Z 1.0                 `n7-Zip         7zip.7zip 26.0     27.0       winget`n"
    $w = @(ConvertFrom-PMWingetTable $t)
    Check 'winget table: Chinese name keeps columns straight' ($w[0].Id -eq 'ARP\X\Y Z' -and $w[0].Version -eq '1.0')
    Check 'winget table: source is read' ($w[1].Source -eq 'winget' -and $w[1].Id -eq '7zip.7zip')
    Set-PMRoots $new
    foreach ($p in '{HOME}\..\x', 'C:\a\..\..\Windows', 'relative\x', '{NOPE}\x', '\\server\x') { $threw = $false; try { [void](Resolve-PMPath $p) } catch { $threw = $true }; Check "unsafe path refused: $p" $threw }

    'Save'
    # A pretend data partition: a folder with its own drive letter.
    $dl = [char[]](90..70) | Where-Object { -not (Test-Path "${_}:\") } | Select-Object -First 1; $dl = "${dl}:"
    [void](New-Item -ItemType Directory "$box\part"); subst $dl "$box\part"
    Check 'a subst letter is not taken for a real drive' (@(Get-PMFixedDrives).Name -notcontains "$dl\" -and @(Get-PMFixedDrives).Count -ge 1)
    Set-PMRoots $old @($dl)
    Put "$dl\loose on data.txt" 'loose'
    Put "$dl\Machines\notes.txt" 'about my VMs'
    Put "$dl\Machines\Ubuntu dev\Ubuntu dev.vmx" 'config'; Put "$dl\Machines\Ubuntu dev\disk.vmdk" 'disk'
    Put "$dl\Machines\Win test\Win test.vmx" 'config'; Put "$dl\Machines\Win test\Win test.vmem" 'memory'
    Put "$($old.DOCUMENTS)\letter.txt" 'hello'
    Put "$($old.DOCUMENTS)\both.txt" 'old version'; (Get-Item "$($old.DOCUMENTS)\both.txt").LastWriteTime = (Get-Date).AddDays(-9)
    Put "$($old.SYSTEMDRIVE)\my project\src\main.py" 'print(1)'
    Put "$($old.SYSTEMDRIVE)\my project\.env" 'TOKEN=abc'
    Put "$($old.SYSTEMDRIVE)\my project\node_modules\x\i.js" 'junk'
    $uni = "caf" + [char]0xE9 + " $cn.txt"
    Put "$($old.SYSTEMDRIVE)\my project\$uni" 'unicode'
    $deep = "$($old.SYSTEMDRIVE)\my project" + ('\' + 'd' * 60) * 5
    [PCMover.Disk]::MakeDir($deep); $s = [PCMover.Disk]::OpenWrite("$deep\deep.txt"); $s.WriteByte(65); $s.Close()
    $s = [PCMover.Disk]::OpenWrite("$deep\deep.pem"); $s.WriteByte(66); $s.Close()
    Put "$($old.HOME)\.ssh\id_rsa" 'PRIVATE KEY'
    Put "$($old.HOME)\.gitconfig" '[user]'
    Put "$($old.HOME)\.gradle\gradle.properties" 'a=old'
    Put "$($old.HOME)\.gradle\caches\big.bin" 'cache'
    Put "$($old.APPDATA)\CoolApp\settings.json" '{"dark":true}'
    Put "$($old.APPDATA)\CoolApp\Cache\c.bin" 'cache'
    Put "$($old.APPDATA)\CoolApp\db\000001.ldb" 'olddb'
    Put "$($old.APPDATA)\Exodus\exodus.wallet\seed.seco" 'SEED'
    Put "$($old.LOCALAPPDATA)\SelfUpdater\Update.exe" 'MZ'
    $s = [IO.File]::Create("$($old.DOWNLOADS)\big.bin"); $s.SetLength(2300MB); $s.Close()   # over 2 GB, where 32-bit sums break
    $f = Get-PMFolderItems
    $items = @($f.Items); $vms = @(); foreach ($i in $items) { $m = Measure-PMItem $i; $v = @(Split-PMMachines $i $m | Where-Object { $_ }); if ($v) { $vms += $v; $m = Measure-PMItem $i }; $i.bytes = $m.Bytes + $m.MatchBytes; $i.files = $m.Files; $i.secretFiles = $m.Matches.Count }
    $items += $vms
    Check 'each virtual machine has its own line' ($vms.Count -eq 2 -and $vms.name -contains 'Ubuntu dev')
    Check 'folder around them no longer counts them' (($items | Where-Object name -eq 'Machines').files -eq 1)
    Check 'a machine that is not shut down is flagged' (($vms | Where-Object name -eq 'Win test').note -match 'suspended' -and ($vms | Where-Object name -eq 'Ubuntu dev').note -match 'Ready')
    Check 'program folders are left out' ($items.name -notcontains 'SelfUpdater')
    Check 'wallet is marked private' (($items | Where-Object name -eq 'Exodus').secret)
    $items = @($items | Where-Object { $_.save })

    # one real registry setting, under a throwaway key
    $def = [pscustomobject]@{ id = 'test'; section = 'x'; name = 'Test setting'; kind = 'reg'; values = @(, @('Software\PCMoverTest', '*')) }
    & $mod { param($d) $script:Cat.settings = @($script:Cat.settings) + $d } $def
    $k = 'HKCU:\Software\PCMoverTest'; if (Test-Path $k) { Remove-Item $k -Recurse }
    [void](New-Item $k); New-ItemProperty $k dw -Value -5 -PropertyType DWord | Out-Null; New-ItemProperty $k bin -Value ([byte[]](1, 2, 255)) -PropertyType Binary | Out-Null
    New-ItemProperty $k ex -Value '%TEMP%\x' -PropertyType ExpandString | Out-Null; New-ItemProperty $k ms -Value @('one') -PropertyType MultiString | Out-Null
    $items += [pscustomobject]@{ id = 'set-test'; group = 'settings'; kind = 'setting'; section = 'x'; name = 'Test setting'; ref = 'test'; detail = ''; note = ''; bytes = 0; secret = $false; save = $true; restore = $true }

    $dest = "$box\usb"; [void](New-Item -ItemType Directory $dest)
    $b = Invoke-PMBackup -Items $items -ByHand @() -NotSaved $f.Left -Destination $dest -Password 'correct horse'
    $b.Problems | ForEach-Object { "        problem: $($_.item): $($_.text)" }
    $pkg = $b.Package
    Check 'no problems reported' ($b.Problems.Count -eq 0)
    $plain = @(cmd /c dir /s /b /a-d "$pkg\data" 2>$null)
    Check 'no private file is in the open part' (-not ($plain -match '\.env$|id_rsa|seco$|\.pem$'))
    Check 'app caches skipped' (-not ($plain -match '\\Cache\\|\\caches\\'))
    $raw = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes("$pkg\vault.bin"))
    Check 'vault does not show names or contents' (-not ($raw -match 'id_rsa|PRIVATE KEY|SEED|TOKEN'))
    Check 'app is copied next to the data' ((Test-Path "$pkg\Start PC Mover.cmd") -and (Test-Path "$pkg\app\Engine.psm1"))
    Check 'wrong password refused' (-not (Test-PMPassword $pkg 'wrong'))

    'Save without a password'
    $b2 = Invoke-PMBackup -Items $items -ByHand @() -NotSaved @() -Destination (New-Item -ItemType Directory "$box\usb2").FullName -Password ''
    Check 'says which private things were not saved' (@($b2.Problems | Where-Object { $_.text -match 'no password' }).Count -ge 3)
    Check 'and makes no vault' (-not (Test-Path "$($b2.Package)\vault.bin"))

    'Save again to the same place'
    $b3 = Invoke-PMBackup -Items @($items | Where-Object name -eq 'Documents') -ByHand @() -NotSaved @() -Destination $dest -Password ''
    $m = Open-PMPackage $pkg
    Check 'earlier folders are still listed' ($m.items.name -contains 'my project')
    Check 'earlier vault is kept' ((Test-Path "$pkg\vault.bin") -and $m.vault)
    $b = Invoke-PMBackup -Items $items -ByHand @() -NotSaved @() -Destination $dest -Password 'correct horse'
    Check 'old vault renamed, not deleted' (@(Get-ChildItem $pkg -Filter 'vault-before-*').Count -eq 1)

    if ($CopyPackageTo) { [void](New-Item -ItemType Directory -Force $CopyPackageTo); robocopy $pkg $CopyPackageTo /E /NFL /NDL /NJH /NJS /NP | Out-Null }

    'Put back on the new PC'
    # The new PC has an empty data partition with the same letter.
    subst $dl /d; [void](New-Item -ItemType Directory "$box\part2"); subst $dl "$box\part2"
    Set-PMRoots $new
    Put "$($new.DOCUMENTS)\both.txt" 'newer version'
    Put "$($new.APPDATA)\CoolApp\settings.json" '{"dark":false}'
    Put "$($new.APPDATA)\CoolApp\db\000009.ldb" 'newdb'
    Put "$($new.HOME)\.gradle\gradle.properties" 'a=new'
    Put "$($new.HOME)\.gradle\caches\keep.bin" 'keep'
    Set-ItemProperty $k dw 7; Remove-ItemProperty $k bin; New-ItemProperty $k extra -Value 'mine' | Out-Null
    $m = Open-PMPackage $pkg
    $r = Invoke-PMRestore -Package $pkg -Items $m.items -Password 'correct horse'
    $r.Failed | ForEach-Object { "        failed: $($_.item): $($_.text)" }
    Check 'nothing failed' ($r.Failed.Count -eq 0 -and $r.FileProblems -eq 0)
    Check 'document arrived' ((Get-Content "$($new.DOCUMENTS)\letter.txt") -eq 'hello')
    Check 'newer file on the new PC is kept' ((Get-Content "$($new.DOCUMENTS)\both.txt") -eq 'newer version')
    Check 'project and its .env arrived' ((Get-Content "$($new.SYSTEMDRIVE)\my project\.env") -eq 'TOKEN=abc')
    Check 'project is exact, node_modules too' (Test-Path "$($new.SYSTEMDRIVE)\my project\node_modules\x\i.js")
    Check 'data partition: loose files and folders' ((Get-Content "$dl\loose on data.txt") -eq 'loose' -and (Test-Path "$dl\Machines\notes.txt"))
    Check 'virtual machine is back in the same place' ((Get-Content "$dl\Machines\Ubuntu dev\disk.vmdk") -eq 'disk')
    Check 'unicode file name survived' (Test-Path "$($new.SYSTEMDRIVE)\my project\$uni")
    $nd = $deep.Replace("$box\old", "$box\new")
    Check 'very long paths survived, plain and private' ([PCMover.Disk]::Exists("$nd\deep.txt") -and [PCMover.Disk]::Exists("$nd\deep.pem"))
    Check 'ssh key arrived' ((Get-Content "$($new.HOME)\.ssh\id_rsa") -eq 'PRIVATE KEY')
    Check 'wallet arrived' ((Get-Content "$($new.APPDATA)\Exodus\exodus.wallet\seed.seco") -eq 'SEED')
    Check 'loose home file arrived' (Test-Path "$($new.HOME)\.gitconfig")
    Check 'app settings replaced, not mixed' ((Get-Content "$($new.APPDATA)\CoolApp\settings.json") -match 'true' -and -not (Test-Path "$($new.APPDATA)\CoolApp\db\000009.ldb"))
    Check 'overlay keeps what was not backed up' ((Test-Path "$($new.HOME)\.gradle\caches\keep.bin") -and (Get-Content "$($new.HOME)\.gradle\gradle.properties") -eq 'a=old')
    $p = Get-ItemProperty $k
    Check 'registry values and types' ((Get-Item $k).GetValue('dw') -eq -5 -and $p.bin[2] -eq 255 -and (Get-Item $k).GetValue('ex', '', 'DoNotExpandEnvironmentNames') -eq '%TEMP%\x' -and (Get-Item $k).GetValueKind('ms') -eq 'MultiString')
    Check 'decrypted temp file is gone' (@(Get-ChildItem "$($new.LOCALAPPDATA)\PC Mover" -Filter *.tmp).Count -eq 0)

    'Putting back by moving, after a direct transfer'
    $n3 = Roots 'third'; Set-PMRoots $n3; Copy-Item $pkg "$box\moved" -Recurse
    $r = Invoke-PMRestore -Package "$box\moved" -Items @($m.items | Where-Object { $_.name -in 'my project', 'Documents' }) -Password 'correct horse' -Move
    Check 'folder is moved, not copied twice' ($r.Failed.Count -eq 0 -and (Test-Path "$($n3.SYSTEMDRIVE)\my project\src\main.py") -and -not (Test-Path "$box\moved\data\$(($m.items | Where-Object name -eq 'my project').id)"))
    Check 'private files still land inside it' ((Get-Content "$($n3.SYSTEMDRIVE)\my project\.env") -eq 'TOKEN=abc')
    Check 'a folder that exists is filled, not replaced' ((Get-Content "$($n3.DOCUMENTS)\letter.txt") -eq 'hello')
    subst $dl /d; Set-PMRoots $n3
    Check 'no such drive on the new PC: goes to the user folder' ((Resolve-PMPath "$dl\Machines") -eq "$([PCMover.Disk]::RealName($n3.HOME))\From drive $($dl[0])\Machines")
    Set-PMRoots $new

    'Turn settings off and on again'
    $r = Invoke-PMRestore -Package $pkg -Items @($m.items | Where-Object { $_.name -in 'CoolApp', 'Test setting' }) -Password ''
    $cfg = @($m.items | Where-Object { $_.name -in 'CoolApp', '.gradle', 'Test setting' })
    $u = Invoke-PMPutBack $cfg
    $u.Failed | ForEach-Object { "        failed: $($_.item): $($_.text)" }
    Check 'app settings are back to this PC''s own, even after two restores' ((Get-Content "$($new.APPDATA)\CoolApp\settings.json") -match 'false' -and (Test-Path "$($new.APPDATA)\CoolApp\db\000009.ldb"))
    Check 'overlay is back' ((Get-Content "$($new.HOME)\.gradle\gradle.properties") -eq 'a=new')
    $p = Get-ItemProperty $k
    Check 'registry is back, extra value untouched' ($p.dw -eq 7 -and -not $p.PSObject.Properties['bin'] -and $p.extra -eq 'mine')
    $u = Invoke-PMPutBack $cfg; Check 'second undo says there is nothing to undo' ($u.Failed.Count -eq 3)
    $r = Invoke-PMRestore -Package $pkg -Items $cfg -Password ''
    Check 'and on again' ($r.Failed.Count -eq 0 -and (Get-Item $k).GetValue('dw') -eq -5)

    'Damage and misuse'
    Set-PMRoots $old
    $h = [IO.File]::Open("$($old.DOCUMENTS)\letter.txt", 'Open', 'Read', 'None')
    $b4 = Invoke-PMBackup -Items @($items | Where-Object name -eq 'Documents') -ByHand @() -NotSaved @() -Destination (New-Item -ItemType Directory "$box\usb4").FullName -Password ''; $h.Close()
    Check 'a file in use is named, with the reason' (@($b4.Problems | Where-Object { $_.text -match 'letter\.txt: an open app' }).Count -eq 1)
    Set-PMRoots $new
    $r = Invoke-PMRestore -Package $pkg -Items @($m.items | Where-Object name -eq '.ssh') -Password ''
    Check 'private item without password is refused' ($r.Failed.Count -eq 1)
    $h = [IO.File]::Open("$($new.APPDATA)\CoolApp\settings.json", 'Open', 'Read', 'None')
    $r = Invoke-PMRestore -Package $pkg -Items @($m.items | Where-Object name -eq 'CoolApp') -Password ''; $h.Close()
    Check 'app in use is reported and left alone' ($r.Failed.Count -eq 1 -and $r.Failed[0].text -match 'in use' -and (Test-Path "$($new.APPDATA)\CoolApp\settings.json"))
    $evil = [pscustomobject]@{ id = 'x'; group = 'apps'; kind = 'npm'; name = 'evil'; ref = 'a & calc'; source = 'npm' }
    $r = Invoke-PMRestore -Package $pkg -Items @($evil) -Password ''; Check 'odd app name is refused' ($r.Failed.Count -eq 1)
    $bytes = [IO.File]::ReadAllBytes("$pkg\vault.bin"); $bytes[200] = $bytes[200] -bxor 1; [IO.File]::WriteAllBytes("$box\broken.bin", $bytes)
    $threw = $false; try { [PCMover.Vault]::Decrypt("$box\broken.bin", 'correct horse', "$box\o.zip") } catch { $threw = $_.Exception.InnerException.Message -match 'damaged' }
    Check 'damaged vault is caught before anything is written' ($threw -and -not (Test-Path "$box\o.zip"))
    $sync.Cancel = $true; $threw = $false; try { Invoke-PMBackup -Items $items -ByHand @() -NotSaved @() -Destination $dest -Password '' } catch { $threw = $true }
    Check 'stop button stops' $threw
}
finally {
    if ($dl -and (subst | Where-Object { $_ -like "$dl*" -and $_ -like '*pcmover-test-*' })) { subst $dl /d }
    if (Test-Path 'HKCU:\Software\PCMoverTest') { Remove-Item 'HKCU:\Software\PCMoverTest' -Recurse }
    if ($box -like "$env:TEMP\pcmover-test-*") { cmd /c rd /s /q "\\?\$box" }
}
"`n$($script:n - $script:bad) of $($script:n) checks passed"
exit $script:bad
