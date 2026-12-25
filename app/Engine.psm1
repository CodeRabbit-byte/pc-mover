# PC Mover engine. Runs on Windows PowerShell 5.1. No user interface in here.
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

if (-not ('PCMover.Disk' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot 'Native.cs') -ReferencedAssemblies 'System.IO.Compression', 'System'
}
Add-Type -AssemblyName System.IO.Compression.FileSystem

$script:Cat = Get-Content (Join-Path $PSScriptRoot 'catalog.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$script:Roots = $null
$script:Sync = $null
$script:FormatVersion = 1

# ---------- shared state, logging, progress ----------

function New-PMSync {
    $s = [hashtable]::Synchronized(@{})
    $s.Log = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $s.Status = ''; $s.Percent = 0.0; $s.Cancel = $false; $s.Done = $false; $s.Error = $null; $s.Result = $null
    $s
}
function Set-PMSync($Sync) { $script:Sync = $Sync; [PCMover.Disk]::Cancel = $false }

function Write-PMLog([string]$Text, [string]$Level = 'info') {
    if ($script:Sync) { [void]$script:Sync.Log.Add([pscustomobject]@{ Time = Get-Date; Level = $Level; Text = $Text }) }
}
function Set-PMProgress([string]$Status, [double]$Percent = -1) {
    if (-not $script:Sync) { return }
    if ($Status) { $script:Sync.Status = $Status }
    if ($Percent -ge 0) { $script:Sync.Percent = [math]::Min([double]100, $Percent) }
}
function Test-PMCancel {
    if ($script:Sync -and $script:Sync.Cancel) { [PCMover.Disk]::Cancel = $true; throw (New-Object OperationCanceledException 'Stopped by you.') }
}

function Get-Prop($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($p -and $null -ne $p.Value) { $p.Value } else { $Default }
}

function Format-PMSize([long]$Bytes) {
    if ($Bytes -ge 1GB) { '{0:N1} GB' -f ($Bytes / 1GB) }
    elseif ($Bytes -ge 1MB) { '{0:N0} MB' -f ($Bytes / 1MB) }
    elseif ($Bytes -gt 0) { '{0:N0} KB' -f [math]::Max([double]1, $Bytes / 1KB) }
    else { '' }
}

# ---------- paths that differ between PCs ----------

function Get-PMFixedDrives {
    # Leaves out letters made with "subst": they are a second name for a folder that is already listed.
    $alias = @(& "$env:windir\System32\subst.exe" | ForEach-Object { $_.Substring(0, 2) })
    [IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady -and $_.Name.TrimEnd('\') -notin $alias }
}
function Set-PMRoots([hashtable]$Override, [string[]]$DataDrives) {
    $script:DataDrives = @($DataDrives | Where-Object { $_ })
    if ($Override) { $script:Roots = @{}; foreach ($k in $Override.Keys) { $script:Roots[$k] = [PCMover.Disk]::RealName($Override[$k]) }; return }
    $script:DataDrives = @(Get-PMFixedDrives | Where-Object { $_.Name.TrimEnd('\') -ne $env:SystemDrive } | ForEach-Object { $_.Name.TrimEnd('\') })
    $h = $env:USERPROFILE
    $dl = $null
    try { $dl = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders').'{374DE290-123F-4565-9164-39C4925E467B}' } catch { }
    if ($dl) { $dl = [Environment]::ExpandEnvironmentVariables($dl) } else { $dl = "$h\Downloads" }
    $od = $env:OneDrive
    $script:Roots = @{
        DESKTOP = [Environment]::GetFolderPath('Desktop'); DOCUMENTS = [Environment]::GetFolderPath('MyDocuments')
        PICTURES = [Environment]::GetFolderPath('MyPictures'); MUSIC = [Environment]::GetFolderPath('MyMusic')
        VIDEOS = [Environment]::GetFolderPath('MyVideos'); DOWNLOADS = $dl
        APPDATA = $env:APPDATA; LOCALAPPDATA = $env:LOCALAPPDATA; HOME = $h
        ONEDRIVE = $(if ($od -and (Test-Path -LiteralPath $od)) { $od } else { $null })
        SYSTEMDRIVE = $env:SystemDrive
    }
    foreach ($k in 'DESKTOP', 'DOCUMENTS', 'PICTURES', 'MUSIC', 'VIDEOS') {
        if (-not $script:Roots[$k]) { $script:Roots[$k] = Join-Path $h ($k.Substring(0, 1) + $k.Substring(1).ToLower()) }
    }
    foreach ($k in @($script:Roots.Keys)) { $script:Roots[$k] = [PCMover.Disk]::RealName($script:Roots[$k]) }
}
function Get-PMRoots { if (-not $script:Roots) { Set-PMRoots }; $script:Roots }
function Get-PMStateDir { Join-Path (Get-PMRoots).LOCALAPPDATA 'PC Mover' }

function ConvertTo-PMToken([string]$Path) {
    $Path = [PCMover.Disk]::RealName($Path)
    $r = Get-PMRoots
    foreach ($k in ($r.Keys | Where-Object { $r[$_] } | Sort-Object { $r[$_].Length } -Descending)) {
        $b = $r[$k].TrimEnd('\')
        if ($Path -eq $b) { return "{$k}" }
        if ($Path.StartsWith("$b\", [StringComparison]::OrdinalIgnoreCase)) { return "{$k}" + $Path.Substring($b.Length) }
    }
    $Path
}
function Resolve-PMPath([string]$Token) {
    $r = Get-PMRoots
    if ($Token -match '(^|\\)\.\.(\\|$)') { throw "Unsafe path in backup: $Token" }
    if ($Token -match '^\{([A-Z]+)\}(.*)$') {
        $k = $Matches[1]; $rest = $Matches[2]
        $b = $r[$k]
        if (-not $b) {
            if ($k -eq 'ONEDRIVE') { $b = Join-Path $r.HOME 'OneDrive (old PC)' } else { throw "Unknown location in backup: $Token" }
        }
        return $b.TrimEnd('\') + $rest
    }
    if ($Token -match '^([A-Za-z]):\\(.*)$') {
        $d = $Matches[1]; $rest = $Matches[2]
        $drive = New-Object IO.DriveInfo $d
        if ($drive.DriveType -eq 'Fixed' -and $drive.IsReady) { return $Token }
        return (Join-Path $r.HOME "From drive $d\$rest").TrimEnd('\')
    }
    throw "Unsafe path in backup: $Token"
}

function Get-PMId([string]$Text) {
    $sha = [Security.Cryptography.SHA1]::Create()
    $h = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text.ToLowerInvariant())), 0, 4).Replace('-', '').ToLower()
    $slug = (($Text -replace '[^A-Za-z0-9]+', '-').Trim('-')).ToLower()
    if ($slug.Length -gt 40) { $slug = $slug.Substring($slug.Length - 40).Trim('-') }
    "$slug-$h"
}

# ---------- running other programs ----------

function Join-PMArgs([string[]]$List) {
    ($List | ForEach-Object {
        if ($_ -ne '' -and $_ -notmatch '[\s"]') { $_ }
        else { '"' + (($_ -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"' }
    }) -join ' '
}
function Invoke-PMProgram {
    param([string]$File, [string[]]$Arguments = @(), [scriptblock]$OnTick, [int]$TimeoutSec = 0, [string]$RawArguments, [switch]$Unicode)
    $p = New-Object Diagnostics.ProcessStartInfo
    $p.FileName = $File
    $p.Arguments = $(if ($RawArguments) { $RawArguments } else { Join-PMArgs $Arguments })
    $p.UseShellExecute = $false; $p.CreateNoWindow = $true
    $p.RedirectStandardOutput = $true; $p.RedirectStandardError = $true; $p.RedirectStandardInput = $true
    $enc = $(if ($Unicode) { [Text.Encoding]::Unicode } else { [Text.Encoding]::UTF8 })
    $p.StandardOutputEncoding = $enc; $p.StandardErrorEncoding = $enc
    $x = [Diagnostics.Process]::Start($p)
    $x.StandardInput.Close()
    $o = $x.StandardOutput.ReadToEndAsync(); $e = $x.StandardError.ReadToEndAsync()
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $x.WaitForExit(250)) {
        if ($script:Sync -and $script:Sync.Cancel) { try { $x.Kill() } catch { }; Test-PMCancel }
        if ($TimeoutSec -and $sw.Elapsed.TotalSeconds -gt $TimeoutSec) { try { $x.Kill() } catch { }; return [pscustomobject]@{ Code = -1; Out = ''; Err = "No answer after $TimeoutSec seconds." } }
        if ($OnTick) { & $OnTick $x }
    }
    # A child left running by an installer can hold the pipe open, so do not wait for it for ever.
    [void]$o.Wait(5000); [void]$e.Wait(1000)
    [pscustomobject]@{ Code = $x.ExitCode
        Out = $(if ($o.IsCompleted) { $o.Result } else { '' }); Err = $(if ($e.IsCompleted) { $e.Result } else { '' }) }
}
function Find-PMWinget {
    $c = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $p = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
    if (Test-Path -LiteralPath $p) { $p }
}
function Update-PMPath {
    $m = [Environment]::GetEnvironmentVariable('Path', 'Machine'); $u = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = "$m;$u"
}

# ---------- installed apps ----------

function Get-PMWidth([char]$c) {
    $n = [int]$c
    if (($n -ge 0x1100 -and $n -le 0x115F) -or ($n -ge 0x2E80 -and $n -le 0xA4CF) -or ($n -ge 0xAC00 -and $n -le 0xD7A3) -or ($n -ge 0xF900 -and $n -le 0xFAFF) -or ($n -ge 0xFE30 -and $n -le 0xFE6F) -or ($n -ge 0xFF00 -and $n -le 0xFF60) -or ($n -ge 0xFFE0 -and $n -le 0xFFE6)) { 2 } else { 1 }
}
function ConvertFrom-PMWingetTable([string]$Text) {
    # Columns line up by screen width, and Chinese or Japanese letters take two cells.
    $lines = @($Text -split "`r?`n" | ForEach-Object { ($_ -split "`r")[-1] })
    $dash = -1
    for ($i = 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^-{20,}\s*$') { $dash = $i; break } }
    if ($dash -lt 1) { return }
    $starts = @(); $col = 0; $prev = ' '
    foreach ($ch in $lines[$dash - 1].ToCharArray()) {
        if ($ch -ne ' ' -and $prev -eq ' ') { $starts += $col }
        $col += Get-PMWidth $ch; $prev = $ch
    }
    if ($starts.Count -lt 4) { return }
    for ($i = $dash + 1; $i -lt $lines.Count; $i++) {
        if (-not $lines[$i].Trim()) { continue }
        $cells = @('') * $starts.Count; $col = 0; $k = 0
        foreach ($ch in $lines[$i].ToCharArray()) {
            while ($k + 1 -lt $starts.Count -and $col -ge $starts[$k + 1]) { $k++ }
            $cells[$k] += $ch; $col += Get-PMWidth $ch
        }
        $src = $(if ($starts.Count -ge 5) { $cells[4].Trim() } else { $cells[3].Trim() })
        $id = $cells[1].Trim()
        if ($id) { [pscustomobject]@{ Name = $cells[0].Trim(); Id = $id; Version = $cells[2].Trim(); Source = $src } }
    }
}
function Get-PMInstalled {
    $w = Find-PMWinget
    if (-not $w) { Write-PMLog 'winget was not found. Get "App Installer" from the Microsoft Store, then scan again.' 'warn'; return }
    $r = Invoke-PMProgram $w @('list', '--accept-source-agreements', '--disable-interactivity') -TimeoutSec 180
    $seen = @{}
    foreach ($a in ConvertFrom-PMWingetTable $r.Out) {
        if ($seen.ContainsKey($a.Id)) { continue }
        $seen[$a.Id] = 1; $a
    }
}
function Get-PMAppLinks {
    $h = @{}
    foreach ($k in 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*') {
        foreach ($e in Get-ItemProperty $k -ErrorAction SilentlyContinue) {
            $n = Get-Prop $e 'DisplayName'
            if (-not $n -or $h.ContainsKey($n)) { continue }
            foreach ($f in 'URLInfoAbout', 'URLUpdateInfo', 'HelpLink') {
                $u = Get-Prop $e $f
                if ($u -and "$u" -match '^https?://') { $h[$n] = "$u"; break }
            }
        }
    }
    $h
}

function Get-PMAppItems {
    $items = @(); $manual = @()
    $all = @(Get-PMInstalled)
    $links = Get-PMAppLinks
    foreach ($a in $all) {
        if ("$($a.Id) $($a.Name)" -match $script:Cat.appHide -or $a.Id -match $script:Cat.appHide -or $a.Name -match $script:Cat.appHide) { continue }
        if ($a.Source -in 'winget', 'msstore') {
            $on = $true; $note = ''; $sec = 'Installed automatically'
            if ($a.Id -match $script:Cat.appHardware) { $on = $false; $note = 'Made for the old PC''s hardware. The new PC gets its own.'; $sec = 'Tied to the old PC''s hardware' }
            foreach ($p in $script:Cat.appOff.PSObject.Properties) { if ($a.Id -match $p.Name) { $on = $false; $note = $p.Value } }
            $items += [pscustomobject]@{ id = 'app-' + (Get-PMId $a.Id); group = 'apps'; kind = 'winget'; section = $sec; name = $a.Name; ref = $a.Id; source = $a.Source; detail = "$($a.Id)  $($a.Version)"; note = $note; bytes = 0L; secret = $false; save = $on; restore = $on }
        }
        elseif ($a.Id -notmatch $script:Cat.manualHide -and $a.Name -notmatch $script:Cat.manualHide -and $a.Id -notmatch $script:Cat.appHardware -and $a.Name -notmatch $script:Cat.appHardware) {
            $u = $links[$a.Name]
            if (-not $u) { $u = 'https://www.google.com/search?q=' + [Uri]::EscapeDataString("$($a.Name) download") }
            $manual += [pscustomobject]@{ title = $a.Name; text = "Version $($a.Version). Not in winget, so download it yourself."; link = $u; section = 'Apps to install yourself' }
        }
    }
    $r = Get-PMRoots
    $sc = Join-Path $r.HOME 'scoop\apps'
    foreach ($d in Get-ChildItem -LiteralPath $sc -Directory -ErrorAction SilentlyContinue | Where-Object Name -ne 'scoop') {
        $items += [pscustomobject]@{ id = 'app-' + (Get-PMId "scoop:$($d.Name)"); group = 'apps'; kind = 'scoop'; section = 'Scoop packages'; name = $d.Name; ref = $d.Name; source = 'scoop'; detail = 'Needs Scoop from scoop.sh first'; note = ''; bytes = 0L; secret = $false; save = $true; restore = $true }
    }
    $nm = Join-Path $r.APPDATA 'npm\node_modules'
    foreach ($d in Get-ChildItem -LiteralPath $nm -Directory -ErrorAction SilentlyContinue | Where-Object Name -notmatch '^\.') {
        $subs = @($d); if ($d.Name.StartsWith('@')) { $subs = @(Get-ChildItem -LiteralPath $d.FullName -Directory | Where-Object Name -notmatch '^\.') }
        foreach ($s in $subs) {
            $n = $(if ($d.Name.StartsWith('@')) { "$($d.Name)/$($s.Name)" } else { $s.Name })
            if (-not (Test-Path -LiteralPath (Join-Path $s.FullName 'package.json'))) { continue }
            $items += [pscustomobject]@{ id = 'app-' + (Get-PMId "npm:$n"); group = 'apps'; kind = 'npm'; section = 'npm global packages'; name = $n; ref = $n; source = 'npm'; detail = 'Needs Node.js'; note = ''; bytes = 0L; secret = $false; save = $true; restore = $true }
        }
    }
    $ej = Join-Path $r.HOME '.vscode\extensions\extensions.json'
    if (Test-Path -LiteralPath $ej) {
        try {
            $ids = @(Get-Content -LiteralPath $ej -Raw -Encoding UTF8 | ConvertFrom-Json | ForEach-Object { $_.identifier.id } | Sort-Object -Unique)
            foreach ($n in $ids) {
                $items += [pscustomobject]@{ id = 'app-' + (Get-PMId "vscode:$n"); group = 'apps'; kind = 'vscode'; section = 'VS Code extensions'; name = $n; ref = $n; source = 'vscode'; detail = 'Needs VS Code'; note = ''; bytes = 0L; secret = $false; save = $true; restore = $true }
            }
        } catch { Write-PMLog "Could not read the VS Code extension list: $($_.Exception.Message)" 'warn' }
    }
    [pscustomobject]@{ Items = $items; Manual = $manual }
}

# ---------- registry values ----------

function Get-PMRegValues($Pairs) {
    $out = @()
    foreach ($p in $Pairs) {
        $path = $p[0]; $name = $p[1]
        $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($path)
        $names = @($name)
        if ($name -eq '*') { $names = $(if ($k) { @($k.GetValueNames()) } else { @() }) }
        foreach ($n in $names) {
            $has = $k -and ($k.GetValueNames() -contains $n)
            if (-not $has) { $out += [pscustomobject]@{ path = $path; name = $n; exists = $false; type = ''; data = $null }; continue }
            $t = "$($k.GetValueKind($n))"; $v = $k.GetValue($n, $null, 'DoNotExpandEnvironmentNames')
            if ($t -eq 'Binary') { $v = [Convert]::ToBase64String($v) } elseif ($t -eq 'MultiString') { $v = @($v) }
            $out += [pscustomobject]@{ path = $path; name = $n; exists = $true; type = $t; data = $v }
        }
        if ($k) { $k.Close() }
    }
    , $out
}
function Set-PMRegValues($Values) {
    $bad = 0
    foreach ($v in $Values) {
        try {
            if (-not $v.exists) {
                $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($v.path, $true)
                if ($k) { $k.DeleteValue($v.name, $false); $k.Close() }
                continue
            }
            $d = $v.data
            switch ($v.type) {
                'Binary' { $d = [byte[]][Convert]::FromBase64String("$d") }
                'DWord' { $d = [BitConverter]::ToInt32([BitConverter]::GetBytes([long]$d), 0) }
                'QWord' { $d = [long]$d }
                'MultiString' { $d = [string[]]@($d) }
                default { $d = "$d" }
            }
            $k = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($v.path)
            $k.SetValue($v.name, $d, [Microsoft.Win32.RegistryValueKind]$v.type); $k.Close()
        } catch { $bad++; Write-PMLog "Windows refused $($v.path)\$($v.name): $($_.Exception.Message)" 'warn' }
    }
    $bad
}
function Get-PMSettingText($Setting, $Values) {
    $words = Get-Prop $Setting 'words'
    $real = @($Values | Where-Object { $_.exists })
    if (-not $real) { return 'Windows default' }
    if ($words) { return "$(Get-Prop $words "$($real[0].data)" "$($real[0].data)")" }
    if ($Setting.id -eq 'mouse') {
        $s = $real | Where-Object name -eq 'MouseSensitivity' | Select-Object -First 1
        if ($s) { return "Speed $($s.data) of 20" }
    }
    'Custom'
}
function Get-PMSettingDefs { $script:Cat.settings }

function Get-PMSettingNow($Def) {
    # What this PC has right now: text for the screen, and data to save.
    $r = Get-PMRoots
    switch ($Def.kind) {
        'reg' { $v = Get-PMRegValues $Def.values; return [pscustomobject]@{ Text = Get-PMSettingText $Def $v; Values = $v; Files = @(); Has = [bool]@($v | Where-Object { $_.exists }) } }
        'env' {
            $v = Get-PMRegValues (, @('Environment', '*'))
            $v = @($v | Where-Object { $_.name -notin 'TEMP', 'TMP', 'OneDrive', 'OneDriveConsumer', 'OneDriveCommercial', 'ChocolateyLastPathUpdate' })
            return [pscustomobject]@{ Text = "$($v.Count) variables"; Values = $v; Files = @(); Has = $v.Count -gt 0 }
        }
        'run' {
            $v = Get-PMRegValues (, @('Software\Microsoft\Windows\CurrentVersion\Run', '*'))
            $v = @($v | Where-Object { $_.name -notmatch 'MicrosoftEdgeAutoLaunch' })
            return [pscustomobject]@{ Text = "$($v.Count) programs"; Values = $v; Files = @(); Has = $v.Count -gt 0 }
        }
        'wallpaper' {
            $f = Join-Path $r.APPDATA 'Microsoft\Windows\Themes\TranscodedWallpaper'
            $v = Get-PMRegValues @(@('Control Panel\Desktop', 'WallPaper'), @('Control Panel\Desktop', 'WallpaperStyle'), @('Control Panel\Desktop', 'TileWallpaper'))
            $has = Test-Path -LiteralPath $f
            return [pscustomobject]@{ Text = $(if ($has) { 'Picture' } else { 'None' }); Values = $v; Files = @($f | Where-Object { $has }); Has = $has }
        }
        'fonts' {
            $d = Join-Path $r.LOCALAPPDATA 'Microsoft\Windows\Fonts'
            $f = @(Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue | ForEach-Object FullName)
            $v = Get-PMRegValues (, @('Software\Microsoft\Windows NT\CurrentVersion\Fonts', '*'))
            return [pscustomobject]@{ Text = "$($f.Count) font files"; Values = $v; Files = $f; Has = $f.Count -gt 0 }
        }
        'file' {
            $f = @($Def.files | ForEach-Object { Resolve-PMPath $_ } | Where-Object { Test-Path -LiteralPath $_ })
            return [pscustomobject]@{ Text = $(if ($f) { 'Saved file' } else { 'Not set up' }); Values = @(); Files = $f; Has = $f.Count -gt 0 }
        }
        'hosts' {
            $f = Join-Path $env:windir 'System32\drivers\etc\hosts'
            $n = @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\s*[^#\s]' }).Count
            return [pscustomobject]@{ Text = "$n entries"; Values = @(); Files = @($f); Has = $n -gt 0 }
        }
    }
}

# ---------- scanning ----------

function New-PMFolderItem($Path, $Group, $Section, $Name, $Exclude, $TopOnly, $Mode, $Save, $Restore, $Note, $Secret) {
    $tok = ConvertTo-PMToken $Path
    if ($TopOnly) { $tok2 = "$tok|top" } else { $tok2 = $tok }
    [pscustomobject]@{
        id = Get-PMId $tok2; group = $Group; kind = 'folder'; section = $Section; name = $Name; path = $tok; topOnly = [bool]$TopOnly
        mode = $Mode; exclude = @($Exclude | Where-Object { $_ }); detail = $Path; note = "$Note"; bytes = 0L; files = 0; largest = 0L
        secret = [bool]$Secret; secretFiles = 0; save = [bool]$Save; restore = [bool]$Restore
    }
}
function Get-PMSkipDirs($Item, [string]$Source) {
    $d = @($script:Cat.skipDirsAlways)
    if ($Item.group -eq 'configs') { $d += $script:Cat.skipDirsConfig }
    foreach ($e in $Item.exclude) { if ($e -match '^\{|^[A-Za-z]:\\') { $d += (Resolve-PMPath $e) } else { $d += (Join-Path $Source $e) } }
    $d
}
function Measure-PMItem($Item) {
    $src = Resolve-PMPath $Item.path
    $match = $(if ($Item.secret) { @('*') } else { @($script:Cat.secretFiles) })
    [PCMover.Disk]::Walk($src, [string[]](Get-PMSkipDirs $Item $src), [string[]]$script:Cat.skipFiles, [string[]]$match, $Item.topOnly)
}
function Test-PMProgramFolder([string]$Path) {
    # Self-updating apps keep their program files in AppData. Those get reinstalled, not copied.
    if (Test-Path -LiteralPath (Join-Path $Path 'Update.exe')) { return $true }
    [bool](Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue | Where-Object { ($_.PSIsContainer -and $_.Name -match '^app-\d') -or (-not $_.PSIsContainer -and $_.Extension -eq '.exe') } | Select-Object -First 1)
}

function Get-PMFolderItems {
    $r = Get-PMRoots; $c = $script:Cat; $items = @(); $left = @()
    $isLink = { param($d) ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $d.LinkType }

    # Your folders
    $shell = @()
    foreach ($k in 'DESKTOP', 'DOCUMENTS', 'PICTURES', 'DOWNLOADS', 'MUSIC', 'VIDEOS') {
        if (-not (Test-Path -LiteralPath $r[$k])) { continue }
        $shell += $r[$k]
        $items += New-PMFolderItem $r[$k] 'folders' 'Your folders' ($k.Substring(0, 1) + $k.Substring(1).ToLower()) @() $false 'merge' $true $true '' $false
    }
    if ($r.ONEDRIVE) {
        $ex = @($shell | Where-Object { $_.StartsWith("$($r.ONEDRIVE)\", [StringComparison]::OrdinalIgnoreCase) } | ForEach-Object { ConvertTo-PMToken $_ })
        $items += New-PMFolderItem $r.ONEDRIVE 'folders' 'Your folders' 'OneDrive (everything else)' $ex $false 'merge' $true $false 'OneDrive brings this back by itself when you sign in.' $false
    }
    $items += New-PMFolderItem $r.HOME 'folders' 'Your folders' 'Loose files in your user folder' @() $true 'merge' $true $true '' $false

    # Folders on the drives
    $drives = @($r.SYSTEMDRIVE) + $script:DataDrives
    foreach ($dr in $drives) {
        if ($dr -ne $r.SYSTEMDRIVE) { $items += New-PMFolderItem "$dr\" 'folders' "Folders on $dr" "Loose files on $dr" @() $true 'merge' $true $true '' $false }
        foreach ($d in Get-ChildItem -LiteralPath "$dr\" -Directory -Force -ErrorAction SilentlyContinue) {
            if ($d.Name -in $c.rootSkip -or (& $isLink $d)) { continue }
            $on = $d.Name -notin $c.rootOff
            $items += New-PMFolderItem $d.FullName 'folders' "Folders on $dr" $d.Name @() $false 'merge' $on $on $(if (-not $on) { 'Usually not needed on a new PC.' }) ($d.Name -match $c.secretFolders)
        }
    }
    foreach ($d in Get-ChildItem -LiteralPath $r.HOME -Directory -Force -ErrorAction SilentlyContinue) {
        if ($d.Name -in $c.homeSkip -or (& $isLink $d)) { if ($d.Name -match '^\.') { $left += $d.FullName }; continue }
        $sec = $d.Name -match $c.secretFolders
        if ($d.Name.StartsWith('.')) {
            $rule = $c.configRules | Where-Object { (Resolve-PMPath $_.path) -eq $d.FullName } | Select-Object -First 1
            $ex = @(Get-Prop $rule 'exclude' @())
            $items += New-PMFolderItem $d.FullName 'configs' $(if ($sec) { 'Keys and wallets' } else { 'Tool settings' }) $d.Name $ex $false $(if ($ex) { 'overlay' } else { 'replace' }) $true $true (Get-Prop $rule 'note' '') $sec
        } else {
            $items += New-PMFolderItem $d.FullName 'folders' $(if ($sec) { 'Keys and wallets' } else { 'Folders in your user folder' }) $d.Name @() $false 'merge' $true $true '' $sec
        }
    }

    # App settings
    foreach ($e in $c.extraConfigs) {
        $p = Resolve-PMPath $e.path
        foreach ($m in @($(if ($p -match '\*') { Get-Item -Path $p -ErrorAction SilentlyContinue } else { Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }))) {
            if (-not $m -or -not $m.PSIsContainer) { continue }
            $on = Get-Prop $e 'save' $true
            $items += New-PMFolderItem $m.FullName 'configs' $(if ($e.name -match 'profiles') { 'Browsers' } else { 'App settings' }) $e.name (Get-Prop $e 'exclude' @()) $false 'replace' $on (Get-Prop $e 'restore' $on) (Get-Prop $e 'note' '') (Get-Prop $e 'secret' $false)
        }
    }
    foreach ($k in 'APPDATA', 'LOCALAPPDATA') {
        $skip = $(if ($k -eq 'APPDATA') { $c.roamingSkip } else { $c.localSkip })
        foreach ($d in Get-ChildItem -LiteralPath $r[$k] -Directory -Force -ErrorAction SilentlyContinue) {
            if (& $isLink $d) { continue }
            if ($d.Name -in $skip -or $d.Name -match '-updater$') { $left += $d.FullName; continue }
            if ($k -eq 'LOCALAPPDATA' -and (Test-PMProgramFolder $d.FullName)) { $left += $d.FullName; continue }
            $sec = $d.Name -match $c.secretFolders
            $rule = $c.configRules | Where-Object { (Resolve-PMPath $_.path) -eq $d.FullName } | Select-Object -First 1
            $ex = @(Get-Prop $rule 'exclude' @())
            $section = $(if ($sec) { 'Keys and wallets' } elseif ($k -eq 'APPDATA') { 'App settings' } else { 'App settings (this-PC data)' })
            $items += New-PMFolderItem $d.FullName 'configs' $section $d.Name $ex $false $(if ($ex) { 'overlay' } else { 'replace' }) $true $true (Get-Prop $rule 'note' '') $sec
        }
    }
    [pscustomobject]@{ Items = $items; Left = $left }
}

function Get-PMWslItems {
    $w = Join-Path $env:windir 'System32\wsl.exe'
    if (-not (Test-Path -LiteralPath $w)) { return }
    $out = Invoke-PMProgram $w @('-l', '-q') -TimeoutSec 30 -Unicode
    if ($out.Code -ne 0) { return }
    foreach ($n in ($out.Out -split "`r?`n" | ForEach-Object { $_.Trim([char]0xFEFF, [char]0, ' ') } | Where-Object { $_ -match '^[A-Za-z0-9._-]+$' -and $_ -notmatch '^docker-desktop' })) {
        $size = 0L
        foreach ($k in Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue) {
            $p = Get-ItemProperty $k.PSPath
            if ((Get-Prop $p 'DistributionName') -eq $n) {
                $v = Join-Path ($p.BasePath -replace '^\\\\\?\\', '') 'ext4.vhdx'
                if (Test-Path -LiteralPath $v) { $size = (Get-Item -LiteralPath $v).Length }
            }
        }
        [pscustomobject]@{ id = 'wsl-' + (Get-PMId $n); group = 'configs'; kind = 'wsl'; section = 'Linux (WSL)'; name = $n; ref = $n; detail = 'The whole Linux system, saved as one file'; note = 'Not encrypted. After moving, Linux opens as root until you set the default user again.'; bytes = $size; largest = $size; files = 1; secret = $false; secretFiles = 0; save = $true; restore = $true }
    }
}

function Get-PMByHand($Items, $Manual) {
    $r = Get-PMRoots; $o = @()
    $add = { param($s, $t, $x, $l) [pscustomobject]@{ section = $s; title = $t; text = $x; link = "$l" } }
    $names = ($Items | ForEach-Object { $_.name }) -join '|'
    if ($Items | Where-Object { $_.section -eq 'Keys and wallets' -and $_.name -match 'wallet|monero|exodus|zelcore|coin|bitpay' }) {
        $o += & $add 'Before you wipe the old PC' 'Write down every wallet recovery phrase' 'Open each crypto wallet and copy its recovery phrase onto paper. Then open every wallet on the new PC and check the balance before you erase anything.' ''
    }
    $o += & $add 'Before you wipe the old PC' 'Turn on sync in your browser' 'Saved passwords and sign-ins are locked to the old PC and cannot be copied as files. Turn on sync, or export passwords from the browser''s password manager.' 'https://support.google.com/chrome/answer/185277'
    $o += & $add 'Before you wipe the old PC' 'Check your sign-in codes' 'If any two-step sign-in depends on the old PC, add another method first, or you can be locked out.' ''
    if (Test-Path "$env:ProgramData\MySQL") { $o += & $add 'Before you wipe the old PC' 'Export your MySQL databases' 'Databases live in a protected folder this app does not read. In MySQL Workbench choose Server, then Data Export.' '' }
    if (Test-Path (Join-Path $r.LOCALAPPDATA 'Docker')) { $o += & $add 'Before you wipe the old PC' 'Save Docker data you need' 'Images download again. Volumes, such as database contents, are not included in this backup.' '' }
    if ($names -match 'Adobe|Photoshop|Illustrator') { $o += & $add 'Before you wipe the old PC' 'Sign out of Adobe' 'Sign out in Creative Cloud on the old PC, then install Photoshop and the rest from Creative Cloud on the new PC.' '' }
    $o += & $add 'On the new PC' 'Wi-Fi passwords, default apps and taskbar pins' 'Windows does not let another program move these reliably. Set them again.' ''
    $o += & $add 'On the new PC' 'Sign in to your apps' 'Most apps ask you to sign in again, even when their settings were moved.' ''
    $o + @($Manual)
}

function Split-PMMachines($Item, $Walk) {
    # A virtual machine gets a line of its own, and the folder around it leaves it out.
    $src = (Resolve-PMPath $Item.path).TrimEnd('\')
    if ($Item.group -ne 'folders' -or $Item.secret) { return }
    foreach ($d in $Walk.Machines) {
        $disks = @(Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue)
        $asleep = [bool]($disks | Where-Object { $_.Extension -in '.vmss', '.vmem', '.sav' })
        $note = $(if ($asleep) { 'This machine is running or suspended. Open it and shut it down before you save, or the copy may not start.' } else { 'Shut down. Ready to copy.' })
        if ($d -eq $src) { $Item.section = 'Virtual machines'; $Item.note = $note; continue }
        $vm = New-PMFolderItem $d 'folders' 'Virtual machines' (Split-Path $d -Leaf) @() $false 'merge' $true $true $note $false
        $w = Measure-PMItem $vm
        $vm.bytes = $w.Bytes + $w.MatchBytes; $vm.files = $w.Files + $w.Matches.Count; $vm.largest = $w.Largest; $vm.secretFiles = $w.Matches.Count
        $Item.exclude = @($Item.exclude) + $vm.path
        $vm
    }
}

function Invoke-PMScan {
    Set-PMProgress 'Finding your folders' 1
    $f = Get-PMFolderItems
    $items = @($f.Items); $n = 0; $machines = @()
    foreach ($i in $items) {
        Test-PMCancel
        $n++; Set-PMProgress "Measuring $($i.name)" (2 + 68 * $n / $items.Count)
        $w = Measure-PMItem $i
        $vm = @(Split-PMMachines $i $w | Where-Object { $_ })
        if ($vm) { $machines += $vm; $w = Measure-PMItem $i }
        $i.bytes = $w.Bytes + $w.MatchBytes; $i.files = $w.Files + $w.Matches.Count; $i.largest = $w.Largest; $i.secretFiles = $w.Matches.Count
        if ($i.section -eq 'App settings (this-PC data)' -and $i.bytes -gt 500MB) { $i.save = $false; $i.restore = $false; $i.note = 'Large, and usually rebuilt by the app. Tick it if you know you need it.' }
        if ($i.bytes -ge 200MB) { Write-PMLog "$($i.name)  $(Format-PMSize $i.bytes)" }
        if ($w.Denied.Count) { $i.note = ("$($i.note) $($w.Denied.Count) folders inside are locked by Windows.").Trim() }
    }
    $items = @($machines) + @($items | Where-Object { $_.files -gt 0 })
    Set-PMProgress 'Looking for Linux systems' 72
    $items += @(Get-PMWslItems | Where-Object { $_ })
    Set-PMProgress 'Listing your apps' 75
    $a = Get-PMAppItems
    $items += $a.Items
    Set-PMProgress 'Reading Windows settings' 95
    foreach ($d in $script:Cat.settings) {
        $now = Get-PMSettingNow $d
        if (-not $now.Has) { continue }
        $items += [pscustomobject]@{ id = "set-$($d.id)"; group = 'settings'; kind = 'setting'; section = $d.section; name = $d.name; ref = $d.id; detail = $now.Text; note = Get-Prop $d 'note' ''; bytes = 0L; secret = [bool](Get-Prop $d 'secret' $false); save = $true; restore = [bool](Get-Prop $d 'restore' $true) }
    }
    Set-PMProgress 'Scan finished' 100
    [pscustomobject]@{ Items = $items; ByHand = @(Get-PMByHand $items $a.Manual); NotSaved = @($f.Left | Sort-Object) }
}

# ---------- saving ----------

function Invoke-PMRobocopy($Source, $Target, [string[]]$SkipDirs, [string[]]$SkipFiles, [switch]$TopOnly, [switch]$KeepNewer, [string]$LogFile, [scriptblock]$OnTick, [switch]$Huge) {
    # /XJ skips links so nothing is copied twice. /FFT allows for the 2-second clock on USB sticks.
    $a = @($Source, $Target, '*.*')
    if (-not $TopOnly) { $a += '/E' }
    $a += '/XJ', '/COPY:DAT', '/DCOPY:DAT', '/FFT', '/R:1', '/W:1', '/MT:8', '/NP', '/NFL', '/NDL', '/NJH', "/UNILOG:$LogFile"
    if ($Target.StartsWith('\\')) { $a = @($a | Where-Object { $_ -notin '/R:1', '/W:1' }) + '/R:6', '/W:5' }   # ride out a short network drop
    if ($Huge) { $a += '/J' }   # skips the file cache, which only slows down very large files
    if ($KeepNewer) { $a += '/XO' }
    if ($SkipDirs) { $a += '/XD'; $a += $SkipDirs }
    if ($SkipFiles) { $a += '/XF'; $a += $SkipFiles }
    $x = Invoke-PMProgram (Join-Path $env:windir 'System32\robocopy.exe') $a -OnTick $OnTick
    $err = @()
    if (Test-Path -LiteralPath $LogFile) {
        $err = @(foreach ($l in Get-Content -LiteralPath $LogFile -Encoding Unicode) {
            if ($l -notmatch '\(0x([0-9A-F]{8})\).*?((?:[A-Za-z]:\\|\\\\).+)$') { continue }
            $n = [Convert]::ToInt32($Matches[1], 16); $f = $Matches[2].Trim()
            $why = $(if ($n -in 32, 33) { 'an open app is using it' } elseif ($n -eq 5) { 'Windows does not allow it' } elseif ($n -eq 112) { 'the drive is full' } elseif ($n -in 1392, 23, 1117) { 'the disk could not read it' } elseif ($n -ge 358 -and $n -le 404) { 'it is only online, so open OneDrive and sign in first' } else { "Windows error $n" })
            "${f}: $why"
        }) | Sort-Object -Unique
        $err = @($err)
    }
    [pscustomobject]@{ Code = $x.Code; Ok = ($x.Code -ge 0 -and $x.Code -lt 8); Errors = $err }
}

function Get-PMDriveInfo([string]$Path) {
    $root = [IO.Path]::GetPathRoot($Path)
    if ($root -match '^[A-Za-z]:') { $d = New-Object IO.DriveInfo $root; return [pscustomobject]@{ Root = $root; Free = $d.AvailableFreeSpace; Format = $d.DriveFormat; System = ($root.TrimEnd('\') -eq $env:SystemDrive) } }
    $free = [long]::MaxValue; try { $free = [PCMover.Disk]::Free($root) } catch { }
    [pscustomobject]@{ Root = $root; Free = $free; Format = 'network'; System = $false }
}

function Format-PMRate([double]$PerSecond, [double]$Left) {
    if ($PerSecond -lt 1MB) { return '' }
    $m = $Left / $PerSecond / 60
    $t = $(if ($m -lt 1.5) { 'about a minute left' } elseif ($m -lt 90) { 'about {0:N0} minutes left' -f $m } else { 'about {0:N1} hours left' -f ($m / 60) })
    ', {0:N0} MB a second, {1}' -f ($PerSecond / 1MB), $t
}

function Save-PMJson($Object, [string]$Path) {
    $t = "$Path.new"
    [IO.File]::WriteAllText($t, (ConvertTo-Json $Object -Depth 10), (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath $t -Destination $Path -Force
}
function Read-PMJson([string]$Path) { [IO.File]::ReadAllText($Path) | ConvertFrom-Json }

function Invoke-PMBackup {
    param($Items, $ByHand, $NotSaved, [string]$Destination, [string]$Password)
    $Items = @($Items)
    $Destination = [PCMover.Disk]::RealName($Destination)
    $pkg = Join-Path $Destination "PC Mover - $env:COMPUTERNAME"
    $data = Join-Path $pkg 'data'; $logs = Join-Path $pkg 'logs'
    [void](New-Item -ItemType Directory -Force $data, $logs)
    $drv = Get-PMDriveInfo $pkg
    $folders = @($Items | Where-Object { $_.kind -eq 'folder' })
    $total = [double]($Items | Measure-Object bytes -Sum).Sum
    $problems = New-Object System.Collections.ArrayList
    $note = { param($where, $what) [void]$problems.Add([pscustomobject]@{ item = $where; text = $what }); Write-PMLog "${where}: $what" 'warn' }

    # Put this app next to the data so the new PC can run it from the same drive.
    if ((Resolve-Path $PSScriptRoot).Path -ne (Join-Path $pkg 'app')) {
        [void](New-Item -ItemType Directory -Force (Join-Path $pkg 'app'))
        Copy-Item -Path (Join-Path $PSScriptRoot '*') -Destination (Join-Path $pkg 'app') -Force -Recurse
        Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot) 'Start PC Mover.cmd') -Destination $pkg -Force
    }

    $vFiles = New-Object 'System.Collections.Generic.List[string]'; $vNames = New-Object 'System.Collections.Generic.List[string]'
    $vTexts = New-Object 'System.Collections.Generic.Dictionary[string,string]'
    $saved = @(); $done = 0.0; $secretLeft = 0
    $clock = [Diagnostics.Stopwatch]::StartNew(); $meter = @{ sent = 0.0; last = 0.0; at = 0.0; rate = 0.0 }

    foreach ($i in $folders) {
        Test-PMCancel
        $src = Resolve-PMPath $i.path
        Set-PMProgress "Copying $($i.name)" $(if ($total) { 95 * $done / $total } else { 0 })
        if (-not [PCMover.Disk]::Exists($src)) { & $note $i.name 'The folder is gone.'; continue }
        if ($pkg.StartsWith("$src\", [StringComparison]::OrdinalIgnoreCase) -and $src.Length -le 3) { continue }
        $w = Measure-PMItem $i
        # Only a backup folder inside this item needs leaving out; the rest of it is still copied.
        $skip = @(Get-PMSkipDirs $i $src) + $pkg
        foreach ($m in $w.Matches) {
            if ($m.StartsWith("$pkg\", [StringComparison]::OrdinalIgnoreCase)) { continue }
            if ($Password) { $vFiles.Add($m); $vNames.Add("i/$($i.id)/" + $m.Substring($src.TrimEnd('\').Length + 1).Replace('\', '/')) } else { $secretLeft++ }
        }
        if ($i.secret) {
            if (-not $Password) { & $note $i.name 'Not saved, because no password was set.'; continue }
        } elseif ($w.Files -gt 0) {
            $size = [double]$w.Bytes; $base = $done; $name = $i.name
            $tick = {
                param($proc)
                $d = [math]::Min($size, [PCMover.Disk]::Written($proc)); $now = $clock.Elapsed.TotalSeconds
                $moved = $meter.sent + $d
                if ($now - $meter.at -ge 3) { $rate = [math]::Max([double]0, $moved - $meter.last) / ($now - $meter.at); $meter.rate = $(if ($meter.rate) { 0.7 * $meter.rate + 0.3 * $rate } else { $rate }); $meter.at = $now; $meter.last = $moved }
                Set-PMProgress ("Copying $name" + (Format-PMRate $meter.rate ($total - $base - $d))) $(if ($total) { 95 * ($base + $d) / $total } else { 0 })
            }.GetNewClosure()
            $t = Join-Path $data $i.id
            $rc = Invoke-PMRobocopy $src $t $skip (@($script:Cat.skipFiles) + @($script:Cat.secretFiles)) -TopOnly:$i.topOnly -LogFile (Join-Path $logs "$($i.id).log") -OnTick $tick -Huge:($w.Largest -ge 1GB -and $w.Bytes / $w.Files -ge 32MB)
            $meter.sent += $size
            foreach ($e in $rc.Errors) { & $note $i.name "Not copied: $e" }
            if (-not $rc.Ok -and -not $rc.Errors) { & $note $i.name "The copy failed (robocopy code $($rc.Code))." }
            $got = $(if ([PCMover.Disk]::Exists($t)) { [PCMover.Disk]::Walk($t, @(), @(), @(), $false).Files } else { 0 })
            if ($got -lt $w.Files -and -not $rc.Errors) { & $note $i.name "$($w.Files - $got) of $($w.Files) files are missing from the copy." }
        }
        $done += $i.bytes
        $saved += $i
        Write-PMLog "Saved $($i.name)  $(Format-PMSize $i.bytes)"
    }

    foreach ($i in $Items | Where-Object { $_.kind -eq 'wsl' }) {
        Test-PMCancel
        Set-PMProgress "Exporting Linux: $($i.name)" $(if ($total) { 95 * $done / $total } else { 90 })
        $t = Join-Path $data $i.id; [void](New-Item -ItemType Directory -Force $t)
        $x = Invoke-PMProgram (Join-Path $env:windir 'System32\wsl.exe') @('--export', $i.ref, (Join-Path $t 'distro.tar')) -Unicode
        $done += $i.bytes
        if ($x.Code -ne 0) { & $note $i.name "Linux export failed: $(("$($x.Out) $($x.Err)").Trim())"; continue }
        $saved += $i; Write-PMLog "Saved Linux system $($i.name)"
    }

    Set-PMProgress 'Saving Windows settings' 95
    foreach ($i in $Items | Where-Object { $_.kind -eq 'setting' }) {
        $def = $script:Cat.settings | Where-Object id -eq $i.ref
        $now = Get-PMSettingNow $def
        $t = Join-Path $data $i.id; $names = @()
        if ($i.secret -and -not $Password) { & $note $i.name 'Not saved, because no password was set.'; continue }
        try {
            if ($now.Files) { [void](New-Item -ItemType Directory -Force $t) }
            foreach ($f in $now.Files) { $n = Split-Path $f -Leaf; Copy-Item -LiteralPath $f -Destination (Join-Path $t $n) -Force; $names += $n }
        } catch { & $note $i.name $_.Exception.Message; continue }
        $body = [pscustomobject]@{ values = @($now.Values); files = $names; localAppData = (Get-PMRoots).LOCALAPPDATA; home = (Get-PMRoots).HOME }
        if ($i.secret) { $vTexts["s/$($i.id).json"] = ConvertTo-Json $body -Depth 8 }
        else { Save-PMJson $body (Join-Path $data "$($i.id).json") }
        $saved += $i
    }
    $apps = @($Items | Where-Object { $_.group -eq 'apps' }); $saved += $apps
    Write-PMLog "Saved $(@($saved | Where-Object { $_.kind -eq 'setting' }).Count) Windows settings and a list of $($apps.Count) apps"

    $vault = Join-Path $pkg 'vault.bin'; $hasVault = $false
    if ($Password -and ($vFiles.Count -or $vTexts.Count)) {
        Set-PMProgress "Encrypting $($vFiles.Count) private files" 97
        $fail = New-Object 'System.Collections.Generic.List[string]'
        $count = [PCMover.Vault]::Create("$vault.new", $Password, $vFiles.ToArray(), $vNames.ToArray(), $vTexts, $fail)
        foreach ($f in $fail) { & $note 'Private files' "Could not copy $f" }
        # Never throw away an older vault: it may hold a key this run did not include.
        if (Test-Path -LiteralPath $vault) { Move-Item -LiteralPath $vault -Destination (Join-Path $pkg ("vault-before-{0:yyyyMMdd-HHmmss}.bin" -f (Get-Date))) }
        Move-Item -LiteralPath "$vault.new" -Destination $vault
        if (-not [PCMover.Vault]::TestPassword($vault, $Password)) { throw 'The encrypted file could not be read back. Try another drive.' }
        $hasVault = $true; Write-PMLog "Encrypted $($count + $vTexts.Count) private files"
    }
    if ($secretLeft) { & $note 'Private files' "$secretLeft files that look like keys, tokens or wallets were not saved, because no password was set." }

    # Keep entries from an earlier run into the same place, so a second run adds to it.
    $mf = Join-Path $pkg 'manifest.json'; $keep = @()
    if (Test-Path -LiteralPath $mf) {
        try { $ids = @($saved | ForEach-Object id); $keep = @((Read-PMJson $mf).items | Where-Object { $_.id -notin $ids -and -not $_.secret -and ($_.group -eq 'apps' -or (Test-Path -LiteralPath (Join-Path $data $_.id)) -or (Test-Path -LiteralPath (Join-Path $data "$($_.id).json"))) }) } catch { }
    }
    $r = Get-PMRoots
    Save-PMJson ([pscustomobject]@{
        format = $script:FormatVersion; computer = $env:COMPUTERNAME; user = (Split-Path $r.HOME -Leaf); home = $r.HOME; windows = [Environment]::OSVersion.Version.ToString()
        saved = (Get-Date).ToString('s'); vault = ($hasVault -or (Test-Path -LiteralPath $vault)); items = @($saved) + $keep; byHand = @($ByHand); problems = @($problems)
    }) $mf
    Write-PMReport $pkg @($saved) @($problems) @($ByHand) @($NotSaved)
    Set-PMProgress 'Backup finished' 100
    [pscustomobject]@{ Package = $pkg; Problems = @($problems); Count = @($saved).Count; Report = (Join-Path $pkg 'Report.html') }
}

function Write-PMReport($Pkg, $Saved, $Problems, $ByHand, $NotSaved) {
    $e = { param($t) [Net.WebUtility]::HtmlEncode("$t") }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append("<!doctype html><meta charset=utf-8><title>PC Mover report</title><style>body{font:15px/1.5 'Segoe UI',sans-serif;max-width:900px;margin:40px auto;padding:0 20px;color:#1c2421}h1{font-size:26px}h2{font-size:18px;margin-top:36px;border-bottom:2px solid #1c2421}td{padding:4px 14px 4px 0;vertical-align:top}.w{color:#9a3412}small{color:#5a6560}</style>")
    [void]$sb.Append("<h1>Backup of $(& $e $env:COMPUTERNAME), $(Get-Date -Format 'd MMMM yyyy, HH:mm')</h1>")
    [void]$sb.Append("<h2>Problems ($($Problems.Count))</h2><table>")
    if (-not $Problems) { [void]$sb.Append('<tr><td>None. Every file was copied.') }
    foreach ($p in $Problems) { [void]$sb.Append("<tr class=w><td>$(& $e $p.item)<td>$(& $e $p.text)") }
    [void]$sb.Append('</table><h2>Things only you can do</h2><table>')
    foreach ($b in $ByHand) {
        $t = & $e $b.title; if ($b.link -match '^https?://') { $t = "<a href=`"$(& $e $b.link)`">$t</a>" }
        [void]$sb.Append("<tr><td><b>$t</b><td>$(& $e $b.text)")
    }
    [void]$sb.Append('</table><h2>Saved</h2><table>')
    foreach ($i in $Saved) { [void]$sb.Append("<tr><td>$(& $e $i.name)<td><small>$(& $e $i.detail)</small><td>$(Format-PMSize $i.bytes)") }
    [void]$sb.Append('</table><h2>Left out on purpose</h2><p>App caches, program files and updaters that come back when you install the app. Your own folders are copied whole, including node_modules and .git.</p><table>')
    foreach ($n in $NotSaved) { [void]$sb.Append("<tr><td><small>$(& $e $n)</small>") }
    [void]$sb.Append('</table>')
    [IO.File]::WriteAllText((Join-Path $Pkg 'Report.html'), $sb.ToString(), (New-Object Text.UTF8Encoding $false))
}

# ---------- putting back ----------

function Open-PMPackage([string]$Path) {
    $f = Join-Path $Path 'manifest.json'
    if (-not (Test-Path -LiteralPath $f)) { return }
    $m = Read-PMJson $f
    if ($m.format -gt $script:FormatVersion) { throw 'This backup was made by a newer PC Mover. Use the copy of the app that is next to the backup.' }
    $m | Add-Member package $Path -Force
    $m | Add-Member received (Test-Path -LiteralPath (Join-Path (Split-Path $Path) 'received.json')) -Force
    $m
}
function Test-PMPassword([string]$Package, [string]$Password) { [PCMover.Vault]::TestPassword((Join-Path $Package 'vault.bin'), $Password) }

function Get-PMState {
    $f = Join-Path (Get-PMStateDir) 'state.json'
    $s = @{ settings = @{}; configs = @{} }
    if (Test-Path -LiteralPath $f) {
        $j = Read-PMJson $f
        foreach ($k in 'settings', 'configs') { foreach ($p in $j.$k.PSObject.Properties) { $s[$k][$p.Name] = $p.Value } }
    }
    $s
}
function Save-PMState($State) {
    [void](New-Item -ItemType Directory -Force (Get-PMStateDir))
    Save-PMJson ([pscustomobject]@{ settings = [pscustomobject]$State.settings; configs = [pscustomobject]$State.configs }) (Join-Path (Get-PMStateDir) 'state.json')
}
function Get-PMAside([string]$Id) { Join-Path (Get-PMStateDir) ("replaced\{0:yyyyMMdd-HHmmss-fff}\$Id" -f (Get-Date)) }
function Move-PMAside([string]$Path, [string]$Id) {
    $to = Get-PMAside $Id
    [void](New-Item -ItemType Directory -Force (Split-Path $to))
    try { [IO.Directory]::Move($Path, $to) } catch { throw "It is in use. Close the app and try again. ($($_.Exception.InnerException.Message))" }
    $to
}

function Expand-PMVaultItem($Zip, [string]$Prefix, [string]$Target, [bool]$KeepNewer) {
    $n = 0
    foreach ($e in $Zip.Entries) {
        if (-not $e.FullName.StartsWith($Prefix, [StringComparison]::Ordinal)) { continue }
        $rel = $e.FullName.Substring($Prefix.Length).Replace('/', '\')
        if (-not $rel -or $rel -match '(^|\\)\.\.(\\|$)' -or $rel -match '^\\|:') { Write-PMLog "Skipped an unsafe name in the vault: $rel" 'warn'; continue }
        $to = $Target.TrimEnd('\') + '\' + $rel
        if ($KeepNewer -and (Test-Path -LiteralPath $to) -and (Get-Item -LiteralPath $to -Force).LastWriteTime -gt $e.LastWriteTime.DateTime.AddSeconds(2)) { continue }
        try { [PCMover.Vault]::Extract($e, $to); $n++ } catch { Write-PMLog "Could not write ${to}: $($_.Exception.Message)" 'warn'; $script:RestoreBad++ }
    }
    $n
}

function Move-PMFolder([string]$From, [string]$To) {
    # Same drive and nothing there yet: rename instead of copying, so 100 GB takes a moment and no extra space.
    if ((Split-Path $From -Qualifier) -ne (Split-Path $To -Qualifier) -or (Test-Path -LiteralPath $To)) { return $false }
    [PCMover.Disk]::MakeDir((Split-Path $To))
    try { [IO.Directory]::Move($From, $To) } catch { return $false }
    # The files belong to the temporary account until this. Git refuses folders that someone else owns.
    $me = '*' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value; $ic = "$env:windir\System32\icacls.exe"
    $a = Invoke-PMProgram $ic @($To, '/setowner', $me, '/T', '/C', '/Q'); $b = Invoke-PMProgram $ic @($To, '/reset', '/T', '/C', '/Q')
    if ($a.Code -or $b.Code) { Write-PMLog "${To}: some files kept the old permissions" 'warn' }
    $true
}
function Restore-PMFolder($Item, $Pkg, $Zip, $State, [bool]$Move) {
    $src = Join-Path $Pkg "data\$($Item.id)"; $dst = Resolve-PMPath $Item.path
    $log = Join-Path (Get-PMStateDir) "logs\$($Item.id).log"; [void](New-Item -ItemType Directory -Force (Split-Path $log))
    if ($Item.secret -and -not $Zip) { throw 'Needs the backup password.' }
    $merge = $Item.mode -eq 'merge'
    if (-not $merge) {
        $first = -not $State.configs.ContainsKey($Item.id); $aside = $null
        if (Test-Path -LiteralPath $dst) {
            if ($Item.mode -eq 'overlay') {
                $aside = Get-PMAside $Item.id
                $rc = Invoke-PMRobocopy $dst $aside (Get-PMSkipDirs $Item $dst) @() -LogFile $log
                if (-not $rc.Ok) { throw 'Could not keep a copy of what is there now, so nothing was changed.' }
            } else { $aside = Move-PMAside $dst $Item.id }
        }
        # Remember only the new PC's own version, not one this app put there.
        if ($first) { $State.configs[$Item.id] = [pscustomobject]@{ target = $dst; original = $aside; mode = $Item.mode }; Save-PMState $State }
    }
    if ($Move -and $merge -and -not $Item.topOnly -and (Test-Path -LiteralPath $src) -and (Move-PMFolder $src $dst)) { Write-PMLog "$($Item.name): moved into place" }
    elseif (Test-Path -LiteralPath $src) {
        $rc = Invoke-PMRobocopy $src $dst @() @() -TopOnly:$Item.topOnly -KeepNewer:$merge -LogFile $log
        foreach ($e in $rc.Errors) { Write-PMLog "$($Item.name): not written: $e" 'warn'; $script:RestoreBad++ }
        if (-not $rc.Ok -and -not $rc.Errors) { throw "The copy failed (robocopy code $($rc.Code))." }
    }
    if ($Zip) { [void](Expand-PMVaultItem $Zip "i/$($Item.id)/" $dst $merge) }
    elseif ($Item.secretFiles) { Write-PMLog "$($Item.name): $($Item.secretFiles) private files were left out because no password was given." 'warn' }
}

function Install-PMApp($Item) {
    $n = $Item.ref
    if ($n -notmatch '^[@A-Za-z0-9._/+\-]+$') { throw 'The app name in the backup looks wrong, so it was skipped.' }
    switch ($Item.kind) {
        'winget' {
            $w = Find-PMWinget; if (-not $w) { throw 'winget is missing. Get "App Installer" from the Microsoft Store.' }
            $x = Invoke-PMProgram $w @('install', '--id', $n, '--exact', '--source', $Item.source, '--silent', '--no-upgrade', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity') -TimeoutSec 3600
            # 0x8A150061: winget found it already installed.
            if ($x.Code -eq 0 -or $x.Code -eq -1978335135) { return }
        }
        'npm' { Update-PMPath; if (-not (Get-Command npm.cmd -ErrorAction SilentlyContinue)) { throw 'Install Node.js first, then try again.' }
            $x = Invoke-PMProgram "$env:windir\System32\cmd.exe" -RawArguments "/d /c npm.cmd install -g $n" -TimeoutSec 900; if ($x.Code -eq 0) { return } }
        'vscode' { Update-PMPath; if (-not (Get-Command code.cmd -ErrorAction SilentlyContinue)) { throw 'Install VS Code first, then try again.' }
            $x = Invoke-PMProgram "$env:windir\System32\cmd.exe" -RawArguments "/d /c code.cmd --install-extension $n" -TimeoutSec 600; if ($x.Code -eq 0) { return } }
        'scoop' { Update-PMPath; if (-not (Get-Command scoop.cmd -ErrorAction SilentlyContinue)) { throw 'Install Scoop from scoop.sh first, then try again.' }
            $x = Invoke-PMProgram "$env:windir\System32\cmd.exe" -RawArguments "/d /c scoop.cmd install $n" -TimeoutSec 1800; if ($x.Code -eq 0) { return } }
        default { throw "Unknown app type: $($Item.kind)" }
    }
    $last = @("$($x.Out)`n$($x.Err)" -split "[`r`n]+" | Where-Object { $_ -match '\w{3}' } | Select-Object -Last 1)
    throw "Did not install (code $($x.Code)). $last"
}

function Restore-PMSetting($Item, $Pkg, $Zip, $State) {
    $def = $script:Cat.settings | Where-Object id -eq $Item.ref
    if (-not $def) { throw 'This version of the app does not know that setting.' }
    if ($Item.secret) {
        if (-not $Zip) { throw 'Needs the backup password.' }
        $e = $Zip.GetEntry("s/$($Item.id).json"); if (-not $e) { throw 'It is missing from the vault.' }
        $rd = New-Object IO.StreamReader($e.Open()); try { $body = $rd.ReadToEnd() | ConvertFrom-Json } finally { $rd.Dispose() }
    } else { $body = Read-PMJson (Join-Path $Pkg "data\$($Item.id).json") }
    $src = Join-Path $Pkg "data\$($Item.id)"; $r = Get-PMRoots
    $vals = @($body.values | Where-Object { $_ })
    # The registry part of a backup may only touch the places the catalog lists for that setting.
    $okPaths = switch ($def.kind) { 'reg' { @($def.values | ForEach-Object { $_[0] }) } 'env' { 'Environment' } 'run' { 'Software\Microsoft\Windows\CurrentVersion\Run' } 'wallpaper' { 'Control Panel\Desktop' } 'fonts' { 'Software\Microsoft\Windows NT\CurrentVersion\Fonts' } default { @() } }
    $vals = @($vals | Where-Object { $_.path -in $okPaths })

    if ($def.kind -eq 'env') {
        $new = @()
        foreach ($v in $vals) {
            if ($v.name -eq 'Path') {
                $cur = [Environment]::GetEnvironmentVariable('Path', 'User')
                $have = @("$cur" -split ';' | Where-Object { $_ })
                $add = @("$($v.data)".Replace($body.home, $r.HOME) -split ';' | Where-Object { $_ -and $_ -notin $have -and (Test-Path -LiteralPath ([Environment]::ExpandEnvironmentVariables($_)) -ErrorAction SilentlyContinue) })
                $v.data = ($have + $add) -join ';'
            } elseif ($v.data -is [string]) { $v.data = $v.data.Replace($body.home, $r.HOME) }
            $new += $v
        }
        $vals = $new
    }
    if ($def.kind -eq 'run') {
        $vals = @($vals | Where-Object {
            $c = [Environment]::ExpandEnvironmentVariables("$($_.data)".Replace($body.home, $r.HOME))
            $exe = $(if ($c -match '^\s*"([^"]+)"') { $Matches[1] } elseif ($c -match '^(.+?\.exe)') { $Matches[1] } else { $c })
            $ok = Test-Path -LiteralPath $exe -ErrorAction SilentlyContinue
            if ($ok) { $_.data = "$($_.data)".Replace($body.home, $r.HOME) } else { Write-PMLog "Startup: skipped $($_.name), it is not installed here." }
            $ok })
    }
    if ($def.kind -eq 'hosts') {
        $f = Join-Path $src 'hosts'; $t = Join-Path $env:windir 'System32\drivers\etc\hosts'
        $keep = Join-Path (Get-PMStateDir) 'hosts-original'; [void](New-Item -ItemType Directory -Force (Get-PMStateDir))
        if (-not (Test-Path -LiteralPath $keep)) { Copy-Item -LiteralPath $t -Destination $keep }
        Copy-PMHosts $f $t
        $State.settings[$Item.id] = [pscustomobject]@{ values = @(); files = @([pscustomobject]@{ target = $t; original = $keep }) }; Save-PMState $State
        return
    }

    # Write down what this PC had, once, so "put back" always returns to that.
    if (-not $State.settings.ContainsKey($Item.id)) {
        $seen = @{}; $orig = @()
        foreach ($v in $vals) { $orig += Get-PMRegValues (, @($v.path, $v.name)); $seen["$($v.path)|$($v.name)"] = 1 }
        $of = @()
        $targets = @(); if ($def.kind -eq 'file') { $targets = @($def.files | ForEach-Object { Resolve-PMPath $_ }) }
        foreach ($t in $targets) {
            $o = $null
            if (Test-Path -LiteralPath $t) { $o = Get-PMAside $Item.id; [void](New-Item -ItemType Directory -Force $o); $o = Join-Path $o (Split-Path $t -Leaf); Copy-Item -LiteralPath $t -Destination $o }
            $of += [pscustomobject]@{ target = $t; original = $o }
        }
        $State.settings[$Item.id] = [pscustomobject]@{ values = @($orig); files = $of }; Save-PMState $State
    }

    switch ($def.kind) {
        'file' {
            foreach ($tok in $def.files) {
                $t = Resolve-PMPath $tok; $f = Join-Path $src (Split-Path $t -Leaf)
                if (Test-Path -LiteralPath $f) { [void](New-Item -ItemType Directory -Force (Split-Path $t)); Copy-Item -LiteralPath $f -Destination $t -Force }
            }
            return
        }
        'wallpaper' {
            [void](New-Item -ItemType Directory -Force (Get-PMStateDir))
            $t = Join-Path (Get-PMStateDir) 'wallpaper.jpg'; Copy-Item -LiteralPath (Join-Path $src 'TranscodedWallpaper') -Destination $t -Force
            [void](Set-PMRegValues @($vals | Where-Object name -ne 'WallPaper'))
            if (-not [PCMover.Disk]::SetWallpaper($t)) { throw 'Windows did not accept the picture.' }
            return
        }
        'fonts' {
            $t = Join-Path $r.LOCALAPPDATA 'Microsoft\Windows\Fonts'; [void](New-Item -ItemType Directory -Force $t)
            foreach ($f in Get-ChildItem -LiteralPath $src -File) { if (-not (Test-Path -LiteralPath (Join-Path $t $f.Name))) { Copy-Item -LiteralPath $f.FullName -Destination $t } }
            foreach ($v in $vals) { $v.data = "$($v.data)".Replace($body.localAppData, $r.LOCALAPPDATA) }
        }
    }
    if ((Set-PMRegValues $vals) -gt 0) { throw 'Windows refused part of this setting.' }
}
function Copy-PMHosts([string]$From, [string]$To) {
    try { $p = Start-Process -FilePath "$env:windir\System32\cmd.exe" -ArgumentList "/d /c copy /y `"$From`" `"$To`"" -Verb RunAs -WindowStyle Hidden -PassThru -Wait }
    catch { throw 'The administrator prompt was declined.' }
    if ($p.ExitCode -ne 0) { throw 'Windows refused to change the hosts file.' }
}

function Invoke-PMRestore {
    param([string]$Package, $Items, [string]$Password, [switch]$Move)
    $Items = @($Items); $script:RestoreBad = 0
    $state = Get-PMState; $zip = $null; $tmp = $null; $fails = @(); $ok = 0
    try {
        if ($Password) {
            Set-PMProgress 'Unlocking private files' 1
            [void](New-Item -ItemType Directory -Force (Get-PMStateDir))
            $tmp = Join-Path (Get-PMStateDir) ([Guid]::NewGuid().ToString('N') + '.tmp')
            [PCMover.Vault]::Decrypt((Join-Path $Package 'vault.bin'), $Password, $tmp)
            $zip = [IO.Compression.ZipFile]::OpenRead($tmp)
        }
        # Apps go before their settings, or a fresh install would overwrite what was put back.
        # Extensions and packages go last because they need their app and its settings.
        $order = { $it = $_; switch ($it.kind) { 'winget' { 1 } 'folder' { if ($it.group -eq 'folders') { 2 } else { 3 } } 'wsl' { 4 } 'setting' { 5 } default { 6 } } }
        $n = 0
        foreach ($i in $Items | Sort-Object $order) {
            Test-PMCancel
            $verb = $(if ($i.group -eq 'apps') { 'Installing' } else { 'Putting back' })
            Set-PMProgress "$verb $($i.name)" (2 + 97 * $n / $Items.Count); $n++
            try {
                switch ($i.kind) {
                    'folder' { Restore-PMFolder $i $Package $zip $state ([bool]$Move) }
                    'setting' { Restore-PMSetting $i $Package $zip $state }
                    'wsl' {
                        if ($i.ref -notmatch '^[A-Za-z0-9._-]+$') { throw 'Bad name.' }
                        $to = Join-Path (Get-PMRoots).LOCALAPPDATA "wsl\$($i.ref)"
                        if (Test-Path -LiteralPath $to) { throw 'A Linux system with that name is already here.' }
                        $x = Invoke-PMProgram "$env:windir\System32\wsl.exe" @('--import', $i.ref, $to, (Join-Path $Package "data\$($i.id)\distro.tar")) -Unicode
                        if ($x.Code -ne 0) { throw "Linux import failed. Run 'wsl --install' in Terminal, restart, and try again." }
                    }
                    default { Install-PMApp $i }
                }
                $ok++; Write-PMLog "$($i.name): done"
            } catch [OperationCanceledException] { throw }
            catch { $fails += [pscustomobject]@{ id = $i.id; item = $i.name; text = $_.Exception.Message }; Write-PMLog "$($i.name): $($_.Exception.Message)" 'error' }
        }
    } finally {
        if ($zip) { $zip.Dispose() }
        if ($tmp -and (Test-Path -LiteralPath $tmp)) { Remove-Item -LiteralPath $tmp -Force }
    }
    Set-PMProgress 'Finished' 100
    [pscustomobject]@{ Ok = $ok; Failed = $fails; FileProblems = $script:RestoreBad }
}

function Invoke-PMPutBack {
    # Turns ticked settings and app settings back to what this PC had before.
    param($Items)
    $state = Get-PMState; $ok = 0; $fails = @()
    foreach ($i in @($Items)) {
        Test-PMCancel
        try {
            if ($i.kind -eq 'setting') {
                $s = $state.settings[$i.id]; if (-not $s) { throw 'Not changed by this app, so there is nothing to undo.' }
                foreach ($f in @($s.files | Where-Object { $_ })) {
                    if ($i.ref -eq 'hosts') { Copy-PMHosts $f.original $f.target }
                    elseif ($f.original) { Copy-Item -LiteralPath $f.original -Destination $f.target -Force }
                    elseif (Test-Path -LiteralPath $f.target) { $a = Get-PMAside $i.id; [void](New-Item -ItemType Directory -Force $a); Move-Item -LiteralPath $f.target -Destination $a }
                }
                if ((Set-PMRegValues @($s.values | Where-Object { $_ })) -gt 0) { throw 'Windows refused part of this setting.' }
                if ($i.ref -eq 'wallpaper') { $w = (Get-PMRegValues (, @('Control Panel\Desktop', 'WallPaper')))[0].data; [void][PCMover.Disk]::SetWallpaper("$w") }
                $state.settings.Remove($i.id)
            } elseif ($i.kind -eq 'folder' -and $i.mode -ne 'merge') {
                $c = $state.configs[$i.id]; if (-not $c) { throw 'Not changed by this app, so there is nothing to undo.' }
                if ($c.mode -eq 'overlay') {
                    if (-not $c.original) { if (Test-Path -LiteralPath $c.target) { [void](Move-PMAside $c.target $i.id) } }
                    else {
                        $log = Join-Path (Get-PMStateDir) "logs\$($i.id)-undo.log"; [void](New-Item -ItemType Directory -Force (Split-Path $log))
                        $rc = Invoke-PMRobocopy $c.original $c.target @() @() -LogFile $log
                        if (-not $rc.Ok) { throw 'Some files are in use. Close the app and try again.' }
                    }
                } else {
                    if (Test-Path -LiteralPath $c.target) { [void](Move-PMAside $c.target $i.id) }
                    if ($c.original) { [IO.Directory]::Move($c.original, $c.target) }
                }
                $state.configs.Remove($i.id)
            } else { throw 'Only settings can be put back. Copied folders stay.' }
            Save-PMState $state
            $ok++; Write-PMLog "$($i.name): back to how this PC had it"
        } catch { $fails += [pscustomobject]@{ id = $i.id; item = $i.name; text = $_.Exception.Message }; Write-PMLog "$($i.name): $($_.Exception.Message)" 'error' }
    }
    Set-PMProgress 'Finished' 100
    [pscustomobject]@{ Ok = $ok; Failed = $fails; FileProblems = 0 }
}

# ---------- straight from PC to PC ----------

function New-PMCode {
    # 16 letters and digits without look-alikes: about 79 bits.
    $abc = 'abcdefghjkmnpqrstuvwxyz23456789'; $rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $b = New-Object byte[] 1; $o = ''
    while ($o.Length -lt 16) { $rng.GetBytes($b); if ($b[0] -lt 248) { $o += $abc[$b[0] % 31] } }
    ($o -replace '(.{4})(?!$)', '$1-')
}
function Get-PMAddresses {
    # This PC's addresses, fastest connection first.
    $virtual = 'Virtual|VMware|VirtualBox|TAP|WireGuard|Wintun|VPN|Twingate|Tailscale|Bluetooth|Loopback|Npcap'
    @(foreach ($a in Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -notmatch $virtual }) {
        foreach ($ip in Get-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue) {
            $wifi = $a.PhysicalMediaType -match '802\.11' -or $a.InterfaceDescription -match 'Wi-?Fi|Wireless'
            [pscustomobject]@{ Address = $ip.IPAddress; Wifi = $wifi; Speed = [double]$a.ReceiveLinkSpeed; Text = $(if ($wifi) { 'Wi-Fi' } else { 'Cable' }) + ', {0:N0} Mbps' -f ($a.ReceiveLinkSpeed / 1e6) }
        }
    }) | Sort-Object Wifi, @{ e = 'Speed'; Descending = $true }
}
function Get-PMReceiveFolder {
    $d = Get-PMFixedDrives | Where-Object { $_.DriveFormat -eq 'NTFS' } | Sort-Object AvailableFreeSpace -Descending | Select-Object -First 1
    Join-Path $d.Name 'PC Mover incoming'
}
function Start-PMReceive([string]$Folder) {
    # Asks for administrator permission once. Returns what the old PC needs to connect.
    $dir = Get-PMStateDir; [void](New-Item -ItemType Directory -Force $dir)
    $k = [Guid]::NewGuid().ToString('N'); $code = New-PMCode
    $r = [pscustomobject]@{ Folder = $Folder; Code = $code; Ready = "$dir\$k.ready"; Stop = "$dir\$k.stop"; Process = $null; Started = Get-Date }
    Save-PMJson @{ folder = $Folder; sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value; code = $code; parent = $PID; ready = $r.Ready; stop = $r.Stop } "$dir\$k.job"
    try { $r.Process = Start-Process "$env:windir\System32\WindowsPowerShell\v1.0\powershell.exe" -Verb RunAs -WindowStyle Hidden -PassThru -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $PSScriptRoot 'Receive.ps1')`" -Job `"$dir\$k.job`"" }
    catch { Remove-Item -LiteralPath "$dir\$k.job" -Force -ErrorAction SilentlyContinue; throw 'Receiving needs administrator permission, and the prompt was declined.' }
    $r
}
function Test-PMReceive($Receive) {
    # Nothing while it is starting, $true when it is open, or throws the reason it could not open.
    if (-not (Test-Path -LiteralPath $Receive.Ready)) { if ($Receive.Process.HasExited) { throw 'Receiving could not start.' }; return }
    $a = Read-PMJson $Receive.Ready
    if (-not $a.ok) { throw $a.error }
    $true
}
function Stop-PMReceive($Receive) {
    [IO.File]::WriteAllText($Receive.Stop, ''); [void]$Receive.Process.WaitForExit(15000)
    Remove-Item -LiteralPath $Receive.Ready -Force -ErrorAction SilentlyContinue
}
function Find-PMArrived($Receive) {
    # A backup is complete once its manifest is written, which is the last thing the old PC sends.
    Get-ChildItem -LiteralPath $Receive.Folder -Directory -Filter 'PC Mover - *' -ErrorAction SilentlyContinue | ForEach-Object { Get-Item -LiteralPath (Join-Path $_.FullName 'Report.html') -ErrorAction SilentlyContinue } |
        Where-Object LastWriteTime -gt $Receive.Started | Sort-Object LastWriteTime -Descending | Select-Object -First 1 | ForEach-Object DirectoryName
}
function Connect-PMNewPc([string]$Address, [string]$Code) {
    $Address = $Address.Trim(); $Code = $Code.Trim().ToLower()
    if ($Address -notmatch '^[A-Za-z0-9.\-]+$') { throw 'Type the address exactly as the new PC shows it, such as 192.168.1.20.' }
    $t = New-Object Net.Sockets.TcpClient
    try { if (-not $t.ConnectAsync($Address, 445).Wait(5000)) { throw 'x' } }
    catch { throw "The new PC does not answer at $Address. Check that it still shows the receiving page and that both PCs are on the same cable or Wi-Fi. Turn off any VPN." }
    finally { $t.Close() }
    $share = "\\$Address\PCMover`$"
    try { [PCMover.Disk]::Connect($share, "$Address\pcmover", $Code) }
    catch {
        $n = $_.Exception.InnerException.NativeErrorCode
        if ($n -in 5, 86, 1326) { throw 'The new PC did not accept that code. Type it again.' }
        throw "Could not connect: $($_.Exception.InnerException.Message)"
    }
    $share
}
function Get-PMLink([string]$Address) {
    # Which connection leads to the new PC, in words.
    try {
        $i = (Find-NetRoute -RemoteIPAddress $Address -ErrorAction Stop | Select-Object -First 1).InterfaceIndex
        $a = Get-NetAdapter -InterfaceIndex $i -ErrorAction Stop
        $(if ($a.InterfaceDescription -match 'Wi-?Fi|Wireless') { 'Wi-Fi' } else { 'Cable' }) + ', {0:N0} Mbps.' -f ($a.ReceiveLinkSpeed / 1e6)
    } catch { '' }
}
function Disconnect-PMNewPc([string]$Share) { [PCMover.Disk]::Disconnect($Share) }

# ---------- removing apps from the new PC ----------

function Get-PMRemovable($OldApps, $Installed) {
    $old = @{}; foreach ($o in @($OldApps)) { if ($o) { $old[$o] = 1 } }
    foreach ($a in $Installed) {
        if ($a.Id -match $script:Cat.neverRemove -or $a.Name -match $script:Cat.neverRemove) { continue }
        $b = $a.Id -match $script:Cat.bloat -or $a.Name -match $script:Cat.bloat
        $sec = $(if ($b) { 'Often unwanted' } elseif ($old.ContainsKey($a.Id)) { 'Also on your old PC' } else { 'Everything else' })
        [pscustomobject]@{ id = "rm-$(Get-PMId $a.Id)"; group = 'remove'; kind = 'remove'; section = $sec; name = $a.Name; ref = $a.Id; detail = $a.Id; note = ''; bytes = 0L; secret = $false; save = $false; restore = $false }
    }
}
function Get-PMNewPcInfo($OldApps) {
    # One look at this PC: what could be removed, and which old apps are already here.
    $here = @(Get-PMInstalled)
    [pscustomobject]@{ Removable = @(Get-PMRemovable $OldApps $here); Installed = @($here | ForEach-Object Id) }
}
function Invoke-PMRemove {
    param($Items)
    $Items = @($Items); $w = Find-PMWinget; $ok = 0; $fails = @(); $n = 0
    foreach ($i in $Items) {
        Test-PMCancel
        Set-PMProgress "Removing $($i.name)" (100 * $n / $Items.Count); $n++
        try {
            if ($i.ref -match $script:Cat.neverRemove) { throw 'Windows needs this one.' }
            if ($i.ref -match '^MSIX\\(.+)$') { Remove-AppxPackage -Package $Matches[1] -ErrorAction Stop }
            else {
                $x = Invoke-PMProgram $w @('uninstall', '--id', $i.ref, '--exact', '--silent', '--accept-source-agreements', '--disable-interactivity') -TimeoutSec 1200
                if ($x.Code -ne 0) { throw "The uninstaller stopped (code $($x.Code)). Remove it in Settings, Apps." }
            }
            $ok++; Write-PMLog "$($i.name): removed"
        } catch [OperationCanceledException] { throw }
        catch { $fails += [pscustomobject]@{ id = $i.id; item = $i.name; text = $_.Exception.Message }; Write-PMLog "$($i.name): $($_.Exception.Message)" 'error' }
    }
    Set-PMProgress 'Finished' 100
    [pscustomobject]@{ Ok = $ok; Failed = $fails; FileProblems = 0 }
}

Export-ModuleMember -Function *-PM*
