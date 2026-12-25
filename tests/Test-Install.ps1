# Really installs and removes an app and edits the hosts file, so it only runs on a throwaway CI machine.
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { 'This changes the PC it runs on, so it only runs on GitHub Actions.'; exit 1 }
Import-Module (Join-Path (Split-Path $PSScriptRoot) 'app\Engine.psm1') -Force
$sync = New-PMSync; Set-PMSync $sync
$script:bad = 0
function Check($What, $Cond) { if ($Cond) { "  ok    $What" } else { $script:bad++; "  FAIL  $What" } }
function Show-Failed($R) { $R.Failed | ForEach-Object { "        $($_.item): $($_.text)" } }

$id = 'voidtools.Everything'
$app = [pscustomobject]@{ id = 'app-test'; group = 'apps'; kind = 'winget'; name = 'Everything'; ref = $id; source = 'winget'; secret = $false }
Check 'winget is here' ([bool](Find-PMWinget))
Check 'test app is not installed yet' (@(Get-PMInstalled).Id -notcontains $id)
$r = Invoke-PMRestore -Package $env:TEMP -Items @($app) -Password ''; Show-Failed $r
Check 'app installs on a clean PC' ($r.Ok -eq 1)
$found = @(Get-PMRemovable @() @(Get-PMInstalled) | Where-Object ref -eq $id)
Check 'and then shows on the Remove apps list' ($found.Count -eq 1)
if ($found) { $r = Invoke-PMRemove $found; Show-Failed $r; Check 'app is removed' ($r.Ok -eq 1 -and @(Get-PMInstalled).Id -notcontains $id) }

$hosts = "$env:windir\System32\drivers\etc\hosts"; $before = [IO.File]::ReadAllText($hosts)
$pkg = Join-Path $env:TEMP 'hosts-test'; [void](New-Item -ItemType Directory -Force "$pkg\data\set-hosts")
[IO.File]::WriteAllText("$pkg\data\set-hosts\hosts", "$before`r`n127.0.0.1 pcmover.test`r`n")
[IO.File]::WriteAllText("$pkg\data\set-hosts.json", '{"values":[],"files":["hosts"],"home":"C:\\x","localAppData":"C:\\x"}')
$set = [pscustomobject]@{ id = 'set-hosts'; group = 'settings'; kind = 'setting'; name = 'Hosts file'; ref = 'hosts'; secret = $false }
$r = Invoke-PMRestore -Package $pkg -Items @($set) -Password ''; Show-Failed $r
Check 'hosts file is applied' ([IO.File]::ReadAllText($hosts) -match 'pcmover\.test')
$r = Invoke-PMPutBack @($set); Show-Failed $r
Check 'hosts file undo gives back the exact original' ([IO.File]::ReadAllText($hosts) -ceq $before)
exit $script:bad
