# Sends a pretend PC through a real encrypted Windows share and puts it back by moving.
# It opens a share, an account and a firewall rule, so it only runs on a throwaway CI machine.
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { 'This opens a network share, so it only runs on GitHub Actions.'; exit 1 }
Import-Module (Join-Path (Split-Path $PSScriptRoot) 'app\Engine.psm1') -Force
$sync = New-PMSync; Set-PMSync $sync; $script:bad = 0
function Check($What, $Cond) { if ($Cond) { "  ok    $What" } else { $script:bad++; "  FAIL  $What" } }
function Roots($Name) {
    $h = "C:\pmtest\$Name\Users\$Name"
    $r = @{ HOME = $h; DESKTOP = "$h\Desktop"; DOCUMENTS = "$h\Documents"; PICTURES = "$h\Pictures"; MUSIC = "$h\Music"; VIDEOS = "$h\Videos"; DOWNLOADS = "$h\Downloads"; APPDATA = "$h\AppData\Roaming"; LOCALAPPDATA = "$h\AppData\Local"; ONEDRIVE = $null; SYSTEMDRIVE = "C:\pmtest\$Name" }
    foreach ($v in $r.Values) { if ($v) { [void](New-Item -ItemType Directory -Force $v) } }; $r
}
$old = Roots 'old'; $new = Roots 'new'
$repo = "C:\pmtest\old\my repo"; [void](New-Item -ItemType Directory "$repo\node_modules\x"); 'x' > "$repo\node_modules\x\i.js"
git init -q $repo; 'code' > "$repo\a.txt"; 'SECRET=1' > "$repo\.env"; git -C $repo add a.txt; git -C $repo -c user.name=t -c user.email=t@t commit -qm one; 'edited' > "$repo\a.txt"
$gitBefore = git -C $repo status --porcelain; $head = git -C $repo rev-parse HEAD
[void](New-Item -ItemType Directory 'C:\pmtest\old\vm'); 'x' > 'C:\pmtest\old\vm\big.vmx'
$rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $buf = New-Object byte[] 1MB; $f = [IO.File]::Create('C:\pmtest\old\vm\big.vmdk'); for ($i = 0; $i -lt 2300; $i++) { $rng.GetBytes($buf); $f.Write($buf, 0, $buf.Length) }; $f.Close()
$hash = (Get-FileHash 'C:\pmtest\old\vm\big.vmdk').Hash

Set-PMRoots $new
$rec = Start-PMReceive 'C:\pmtest\incoming'
$t = [Diagnostics.Stopwatch]::StartNew(); while (-not (Test-PMReceive $rec) -and $t.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 300 }
Check 'receiver opens' (Test-PMReceive $rec)
Check 'file with the code is gone' (@(Get-ChildItem (Get-PMStateDir) -Filter *.job).Count -eq 0)
$s = Get-SmbShare 'PCMover$'; Check 'share is encrypted' $s.EncryptData
Check 'lists an address' (@(Get-PMAddresses).Count -ge 1); Get-PMAddresses | ForEach-Object { "        $($_.Address) $($_.Text)" }
$m1 = ''; try { [void](Connect-PMNewPc '127.0.0.1' 'aaaa-bbbb-cccc-dddd') } catch { $m1 = $_.Exception.Message }; Check "wrong code refused: $m1" ($m1 -match 'code')
$share = Connect-PMNewPc '127.0.0.1' " $($rec.Code.ToUpper()) "
Check 'right code connects' (Test-Path $share)
Check 'free space on the new PC is known' ((Get-PMDriveInfo $share).Free -lt [long]::MaxValue)

Set-PMRoots $old
$items = @((Get-PMFolderItems).Items | Where-Object { $_.name -in 'my repo', 'vm' }); foreach ($i in $items) { $w = Measure-PMItem $i; [void](Split-PMMachines $i $w); $i.bytes = $w.Bytes + $w.MatchBytes; $i.files = $w.Files + $w.Matches.Count }
$t.Restart(); $b = Invoke-PMBackup -Items $items -ByHand @() -NotSaved @() -Destination $share -Password 'correct horse'
"        sent $(Format-PMSize (($items | Measure-Object bytes -Sum).Sum)) in $([int]$t.Elapsed.TotalSeconds)s; last status: $($sync.Status)"
$b.Problems | ForEach-Object { "        $($_.item): $($_.text)" }
Check 'sent without problems' ($b.Problems.Count -eq 0)
Disconnect-PMNewPc $share

Set-PMRoots $new
$pkg = Find-PMArrived $rec; Check 'new PC notices it arrived' ([bool]$pkg)
Stop-PMReceive $rec
Check 'share, account and firewall rule are gone' (-not (Get-SmbShare 'PCMover$' -ErrorAction SilentlyContinue) -and -not (Get-LocalUser pcmover -ErrorAction SilentlyContinue) -and -not (Get-NetFirewallRule -DisplayName 'PC Mover (temporary)' -ErrorAction SilentlyContinue))
$m = Open-PMPackage $pkg; Check 'backup is marked as received' $m.received
$t.Restart(); $r = Invoke-PMRestore -Package $pkg -Items $m.items -Password 'correct horse' -Move:$m.received; $r.Failed | ForEach-Object { "        $($_.item): $($_.text)" }
"        put in place in $([math]::Round($t.Elapsed.TotalSeconds, 1))s"
$nr = 'C:\pmtest\new\my repo'
Check 'VM disk is identical (SHA-256)' ((Get-FileHash 'C:\pmtest\new\vm\big.vmdk').Hash -eq $hash)
Check 'it was moved, not copied' (-not (Test-Path "$pkg\data\$(($m.items | Where-Object name -eq 'vm').id)"))
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
Check 'files belong to me' ((Get-Acl "$nr\a.txt").Owner -in $me, 'BUILTIN\Administrators' -and (Get-Acl $nr).Owner -eq $me)
$ErrorActionPreference = 'Continue'; $gitAfter = git -C $nr status --porcelain 2>&1; $ErrorActionPreference = 'Stop'
Check "git repo unchanged, with its unsaved edit: $gitAfter" ("$gitAfter" -eq "$gitBefore" -and "$gitAfter" -match 'a.txt' -and (git -C $nr rev-parse HEAD) -eq $head)
Check 'node_modules and .env are there' ((Test-Path "$nr\node_modules\x\i.js") -and (Get-Content "$nr\.env") -eq 'SECRET=1')
exit $script:bad
