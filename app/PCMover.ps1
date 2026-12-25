# PC Mover window. Start it with "Start PC Mover.cmd". -NoShow builds the window without opening it, for tests.
param([switch]$NoShow)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Xaml
$AppDir = $PSScriptRoot
try { Import-Module (Join-Path $AppDir 'Engine.psm1') -Force }
catch { [void][Windows.MessageBox]::Show("PC Mover could not start.`n`n$($_.Exception.Message)", 'PC Mover'); exit 1 }

$Win = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $AppDir 'ui.xaml')))
$U = @{}
foreach ($n in 'PageStart', 'PageMain', 'PageWork', 'BtnOld', 'BtnNew', 'BtnRecv', 'PageRecv', 'RecvTitle', 'RecvSub', 'RecvBox', 'RecvAddr', 'RecvCode', 'BtnRecvOpen', 'BtnRecvStop', 'BtnPreset', 'BtnSend', 'RailTitle', 'RailSub', 'BtnHome', 'Tabs', 'BtnAll', 'BtnNone', 'Find', 'TabTitle', 'TabSub', 'List', 'DestRow', 'BtnDest', 'DestText', 'PwRow', 'PwLabel', 'Pw1', 'Pw2Row', 'Pw2', 'NoKeys', 'FootNote', 'Total', 'BtnGo', 'WorkTitle', 'WorkSub', 'Bar', 'LogList', 'BtnStop', 'BtnReport', 'BtnExplorer', 'BtnBack') { $U[$n] = $Win.FindName($n) }
$S = @{ Mode = ''; Rows = @{}; Dest = ''; Manifest = $null; Scan = $null; Job = $null; Report = ''; Share = ''; Link = ''; Receive = $null }

$TabInfo = [ordered]@{
    folders  = @('Folders', 'Your files, projects and virtual machines, copied exactly as they are.', 'Files that are newer on this PC are kept. Nothing is deleted.')
    configs  = @('App settings', 'What your apps remember: preferences, profiles, game worlds, keys and wallets.', 'Apply swaps in your old settings and keeps the ones here now. Undo brings those back. Close the app first.')
    apps     = @('Apps', 'Only the list is saved. The new PC downloads a fresh copy of each app.', 'Ticked apps are downloaded and installed. Windows may ask for permission for some of them.')
    settings = @('Windows settings', 'How Windows looks and behaves for you.', 'Apply uses your old PC''s setting. Undo goes back to what this PC had. Switch each one as often as you like.')
    remove   = @('Remove apps', '', 'Apps on this PC now. Nothing is ticked for you. Removing an app cannot be undone from here.')
    hand     = @('Do by hand', 'Things a program cannot move for you. Do the first group before you erase this PC.', 'Things a program cannot move for you.')
}

function Show-Page($Name) { foreach ($p in 'PageStart', 'PageMain', 'PageWork', 'PageRecv') { $U[$p].Visibility = $(if ($p -eq $Name) { 'Visible' } else { 'Collapsed' }) } }
function Show-Message($Text, $Buttons = 'OK', $Icon = 'Information') { [Windows.MessageBox]::Show($Win, $Text, 'PC Mover', $Buttons, $Icon) }
function Get-Field($o, $n, $d) { $p = $o.PSObject.Properties[$n]; if ($p -and $null -ne $p.Value) { $p.Value } else { $d } }

# ---------- background work ----------
function Start-Work {
    param([string]$Title, [string]$Command, [hashtable]$Params = @{}, [scriptblock]$Done, [switch]$Quiet)
    if ($S.Job) { return }
    $sync = New-PMSync
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript({
        param($Dir, $Sync, $Command, $Params)
        try { Import-Module (Join-Path $Dir 'Engine.psm1'); Set-PMSync $Sync; $Sync.Result = & $Command @Params }
        catch { $Sync.Error = $(if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }) }
        finally { $Sync.Done = $true }
    }).AddArgument($AppDir).AddArgument($sync).AddArgument($Command).AddArgument($Params)
    $S.Job = @{ Ps = $ps; Sync = $sync; Done = $Done; Seen = 0; Quiet = [bool]$Quiet; Title = $Title }
    if (-not $Quiet) {
        $U.WorkTitle.Text = $Title; $U.WorkSub.Text = ''; $U.Bar.Value = 0; $U.LogList.Items.Clear()
        $U.BtnStop.Visibility = 'Visible'; $U.BtnStop.IsEnabled = $true
        foreach ($b in 'BtnReport', 'BtnExplorer', 'BtnBack') { $U[$b].Visibility = 'Collapsed' }
        Show-Page 'PageWork'
    }
    [PCMover.Disk]::KeepAwake($true)
    $S.Job.Handle = $ps.BeginInvoke()
    $Timer.Start()
}
$Timer = New-Object Windows.Threading.DispatcherTimer
$Timer.Interval = [TimeSpan]::FromMilliseconds(200)
$Timer.Add_Tick({
    $j = $S.Job; if (-not $j) { $Timer.Stop(); return }
    if (-not $j.Quiet) {
        $U.WorkSub.Text = $j.Sync.Status; $U.Bar.Value = $j.Sync.Percent
        while ($j.Seen -lt $j.Sync.Log.Count) { $U.LogList.Items.Add($j.Sync.Log[$j.Seen]) | Out-Null; $j.Seen++; $U.LogList.ScrollIntoView($U.LogList.Items[$U.LogList.Items.Count - 1]) }
    }
    if ($j.Sync.Done) {
        $Timer.Stop(); $S.Job = $null
        try { [void]$j.Ps.EndInvoke($j.Handle) } catch { }
        $j.Ps.Dispose(); [PCMover.Disk]::KeepAwake($false)
        & $j.Done $j.Sync
    }
})
function Show-Finish($Title, $Sub, [switch]$Report, [switch]$Explorer) {
    $U.WorkTitle.Text = $Title; $U.WorkSub.Text = $Sub; $U.BtnStop.Visibility = 'Collapsed'; $U.BtnBack.Visibility = 'Visible'
    if ($Report) { $U.BtnReport.Visibility = 'Visible' }
    if ($Explorer) { $U.BtnExplorer.Visibility = 'Visible' }
}

# ---------- lists ----------
function New-Row($i, [bool]$On) {
    $r = New-Object PCMover.Row
    $r.Id = $i.id; $r.Name = $i.name; $r.Detail = "$($i.detail)"; $r.Note = "$($i.note)"; $r.Section = $i.section
    $r.Bytes = [long]$i.bytes; $r.SizeText = Format-PMSize $i.bytes; $r.Data = $i; $r.On = $On; $r.Action = ''
    $r.add_PropertyChanged({ param($src, $e) if ($e.PropertyName -eq 'On' -and -not $S.Bulk) { Update-Totals } })
    $r
}
function Set-HandRows($ByHand) {
    $S.Rows.hand = @(foreach ($b in @($ByHand)) {
        $r = New-Object PCMover.Row; $r.Name = $b.title; $r.Detail = $b.text; $r.Section = $b.section; $r.Data = $b; $r.Id = $b.title
        $r.Action = $(if ("$($b.link)" -match '^https?://') { $(if ("$($b.link)" -match 'google\.com/search') { 'Search' } else { 'Open website' }) } else { '' }); $r })
}
function Set-Tabs {
    $S.Bulk = $true; $U.Tabs.Items.Clear()
    foreach ($k in $TabInfo.Keys) {
        if ($k -eq 'remove' -and $S.Mode -ne 'new') { continue }
        $sp = New-Object Windows.Controls.StackPanel; $sp.Tag = $k
        $a = New-Object Windows.Controls.TextBlock; $a.Text = $TabInfo[$k][0]; $a.FontSize = 15
        $b = New-Object Windows.Controls.TextBlock; $b.FontSize = 12; $b.Opacity = 0.8
        [void]$sp.Children.Add($a); [void]$sp.Children.Add($b); [void]$U.Tabs.Items.Add($sp)
    }
    $S.Bulk = $false; $U.Tabs.SelectedIndex = 0; Update-Totals
}
function Get-Tab { if ($U.Tabs.SelectedItem) { $U.Tabs.SelectedItem.Tag } }
function Show-Tab {
    $k = Get-Tab; if (-not $k) { return }
    $U.TabTitle.Text = $TabInfo[$k][0]; $U.TabSub.Text = $TabInfo[$k][$(if ($S.Mode -eq 'new') { 2 } else { 1 })]
    if ($k -eq 'remove' -and $S.Looking) { $U.TabSub.Text = 'Looking at the apps on this PC. This takes a few seconds.' }
    $U.List.ItemTemplate = $Win.Resources[$(if ($k -eq 'hand') { 'HandT' } else { 'RowT' })]
    $l = New-Object 'System.Collections.Generic.List[object]'; foreach ($r in @($S.Rows[$k])) { if ($r) { $l.Add($r) } }
    $v = [Windows.Data.ListCollectionView]::new($l)
    [void]$v.GroupDescriptions.Add((New-Object Windows.Data.PropertyGroupDescription 'Section'))
    $S.View = $v; $U.List.ItemsSource = $v; $U.Find.Text = ''
    $vis = $(if ($k -in 'hand', 'remove') { 'Collapsed' } else { 'Visible' }); $U.BtnAll.Visibility = $vis; $U.BtnNone.Visibility = $vis
    Update-Totals
}
function Get-Ticked([string[]]$Groups) { foreach ($g in $Groups) { foreach ($r in @($S.Rows[$g])) { if ($r -and $r.On) { $r } } } }
$MainTabs = 'folders', 'configs', 'apps', 'settings'
function Test-Private($Rows) { [bool](@($Rows) | Where-Object { $_ -and ((Get-Field $_.Data 'secret' $false) -or (Get-Field $_.Data 'secretFiles' 0) -gt 0) } | Select-Object -First 1) }
function Update-Totals {
    if ($S.Bulk) { return }
    foreach ($t in $U.Tabs.Items) {
        $all = @($S.Rows[$t.Tag] | Where-Object { $_ }); $on = @($all | Where-Object { $_.On })
        $sz = [long]($on | Measure-Object Bytes -Sum).Sum
        $t.Children[1].Text = $(if ($t.Tag -eq 'hand') { "$($on.Count) of $($all.Count) done" } else { "$($on.Count) of $($all.Count)" + $(if ($sz) { ", $(Format-PMSize $sz)" }) })
    }
    $U.BtnPreset.Visibility = $(if ($S.Mode -eq 'old') { 'Visible' } else { 'Collapsed' })
    $rem = (Get-Tab) -eq 'remove'
    $on = @(Get-Ticked $(if ($rem) { 'remove' } else { $MainTabs }))
    $bytes = [long]($on | Measure-Object Bytes -Sum).Sum; $S.Bytes = $bytes
    $U.Total.Text = $(if ($rem -or -not $bytes) { "$($on.Count) ticked" } else { Format-PMSize $bytes })
    $U.BtnGo.IsEnabled = $on.Count -gt 0
    $priv = Test-Private $on
    if ($S.Mode -eq 'old') {
        $U.DestRow.Visibility = 'Visible'; $U.PwRow.Visibility = $(if ($priv) { 'Visible' } else { 'Collapsed' })
        $U.BtnGo.Content = $(if ($S.Share) { 'Send' } else { 'Save' }); $U.PwLabel.Text = 'Password for private files'
        $U.FootNote.Text = 'Keys, wallets, tokens and browser profiles are locked with this password. Nobody can recover it, so write it down. Everything else is saved as normal files.'
        if ($S.Dest) { $d = Get-PMDriveInfo $S.Dest; $U.DestText.Text = "$(if ($S.Share) { "New PC connected. $($S.Link)" } else { $S.Dest })   $(if ($d.Free -lt [long]::MaxValue) { "$(Format-PMSize $d.Free) free" })" } else { $U.DestText.Text = 'Or use a USB drive with enough space' }
    } else {
        $U.DestRow.Visibility = 'Collapsed'; $U.Pw2Row.Visibility = 'Collapsed'
        $U.PwRow.Visibility = $(if (-not $rem -and $S.Manifest -and $S.Manifest.vault) { 'Visible' } else { 'Collapsed' })
        $U.PwLabel.Text = 'Backup password'; $U.BtnGo.Content = $(if ($rem) { 'Remove ticked apps' } else { 'Put on this PC' })
        $U.FootNote.Text = $(if ($rem) { 'You see the list once more before anything is removed.' } else { 'Everything ticked on all tabs. Apps go first, then folders, then settings.' + $(if ($S.Manifest -and $S.Manifest.received) { ' Folders are moved into place, so large ones take only a moment.' }) })
    }
}

# ---------- old PC ----------
function Start-Scan {
    $S.Mode = 'old'
    Start-Work 'Looking through this PC' 'Invoke-PMScan' @{} {
        param($r)
        if ($r.Error) { Show-Finish 'The scan stopped' $r.Error; $U.BtnBack.Visibility = 'Collapsed'; Show-Page 'PageStart'; if ($r.Error -notmatch 'Stopped') { [void](Show-Message $r.Error 'OK' 'Error') }; return }
        $S.Scan = $r.Result; $S.Rows = @{}
        foreach ($g in $MainTabs) { $S.Rows[$g] = @($r.Result.Items | Where-Object group -eq $g | ForEach-Object { New-Row $_ $_.save }) }
        Set-HandRows $r.Result.ByHand
        $U.RailTitle.Text = 'Save this PC'; $U.RailSub.Text = $env:COMPUTERNAME; $U.Pw2Row.Visibility = 'Visible'
        Set-Tabs; Show-Page 'PageMain'
    }
}
function Set-Destination($Path) {
    $S.Dest = $Path; $S.Share = ''
    # A plugged-in USB drive can look like a data partition. Do not copy it onto itself.
    $root = [IO.Path]::GetPathRoot($Path).TrimEnd('\'); $S.Bulk = $true
    if ($root -ne $env:SystemDrive) { foreach ($r in $S.Rows.folders) { if ("$($r.Data.path)".StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase)) { $r.On = $false; $r.Note = 'On the drive you are saving to.' } } }
    $S.Bulk = $false; Show-Tab
}
function Get-SaveProblem {
    # Returns what stops the save, or nothing.
    $on = @(Get-Ticked $MainTabs)
    if (-not $S.Dest) { return 'Choose where to save first.' }
    if (-not (Test-Path -LiteralPath $S.Dest)) { return $(if ($S.Share) { 'The new PC does not answer any more. Connect to it again.' } else { 'That place is not there any more. Plug the drive back in or choose another.' }) }
    if ((Test-Private $on) -and -not $U.NoKeys.IsChecked) {
        if ($U.Pw1.Password.Length -lt 10) { return 'Set a password of at least 10 characters for your private files, or tick "Leave private files out".' }
        if ($U.Pw1.Password -cne $U.Pw2.Password) { return 'The two passwords are not the same.' }
    }
    $d = Get-PMDriveInfo $S.Dest
    if ($d.Format -match '^FAT' -and @($on | Where-Object { (Get-Field $_.Data 'largest' 0) -ge 4GB }).Count) { return "This drive uses the old $($d.Format) format, which cannot hold files over 4 GB, and you have some. Use a drive formatted as exFAT or NTFS." }
    $have = Test-Path -LiteralPath (Join-Path $S.Dest "PC Mover - $env:COMPUTERNAME\manifest.json")
    if (-not $have -and $d.Free -lt $S.Bytes * 1.03) { return "You need about $(Format-PMSize $S.Bytes) and that drive has $(Format-PMSize $d.Free) free. Untick something or use a bigger drive." }
}
function Start-Save {
    $p = Get-SaveProblem; if ($p) { [void](Show-Message $p 'OK' 'Warning'); return }
    if ((Get-PMDriveInfo $S.Dest).System) { if ((Show-Message "That folder is on this PC's own drive. It only helps if you copy it to another drive or it syncs to the cloud.`n`nSave there anyway?" 'YesNo' 'Warning') -ne 'Yes') { return } }
    $names = @('chrome', 'msedge', 'Code', 'Exodus', 'javaw', 'vmware', 'vmware-vmx', 'VirtualBox', 'VirtualBoxVM') | Where-Object { Get-Process $_ -ErrorAction SilentlyContinue }
    if ($names) { if ((Show-Message "These are open: $($names -join ', ').`n`nFiles they are using may be skipped. Close them first for a full copy. Carry on anyway?" 'YesNo' 'Question') -ne 'Yes') { return } }
    $pw = $(if ($U.NoKeys.IsChecked) { '' } else { $U.Pw1.Password })
    Start-Work $(if ($S.Share) { 'Sending to the new PC' } else { 'Saving this PC' }) 'Invoke-PMBackup' @{ Items = @(Get-Ticked $MainTabs | ForEach-Object Data); ByHand = $S.Scan.ByHand; NotSaved = $S.Scan.NotSaved; Destination = $S.Dest; Password = $pw } {
        param($r)
        if ($r.Error) { Show-Finish 'The save did not finish' "$($r.Error) Run it again to the same place and it carries on from where it stopped."; return }
        $x = $r.Result; $S.Report = $x.Report
        $n = @($x.Problems).Count
        Show-Finish $(if ($n) { "$(if ($S.Share) { 'Sent' } else { 'Saved' }), with $n problems to look at" } elseif ($S.Share) { 'Sent' } else { 'Saved' }) $(if ($S.Share) { 'Everything is on the new PC. Carry on there. Read the report for the things only you can do.' } else { "It is in $($x.Package). On the new PC, open that folder and run Start PC Mover. Read the report for the things only you can do." }) -Report
    }
}

# ---------- new PC ----------
function Update-Applied {
    $st = Get-PMState
    foreach ($r in @($S.Rows.settings) + @($S.Rows.configs)) {
        if (-not $r -or $r.Data.kind -eq 'wsl') { continue }
        $on = $st.settings.ContainsKey($r.Id) -or $st.configs.ContainsKey($r.Id)
        $r.State = $(if ($on) { 'Applied' } else { '' }); $r.Action = $(if ($on) { 'Undo' } else { 'Apply' })
    }
}
function Open-Backup($Path) {
    try { $m = Open-PMPackage $Path } catch { [void](Show-Message $_.Exception.Message 'OK' 'Error'); return }
    if (-not $m) { [void](Show-Message 'There is no backup in that folder. Look for a folder called "PC Mover - " and the old PC''s name.' 'OK' 'Warning'); return }
    $S.Mode = 'new'; $S.Manifest = $m; $S.Rows = @{ remove = @() }
    foreach ($g in $MainTabs) { $S.Rows[$g] = @($m.items | Where-Object group -eq $g | ForEach-Object { New-Row $_ $_.restore }) }
    $defs = @{}; foreach ($d in Get-PMSettingDefs) { $defs[$d.id] = $d }
    foreach ($r in $S.Rows.settings) { $d = $defs[$r.Data.ref]; if ($d) { try { $r.Detail = "Old PC: $($r.Data.detail).  This PC: $((Get-PMSettingNow $d).Text)" } catch { } } }
    Set-HandRows $m.byHand; Update-Applied
    $U.RailTitle.Text = 'Set up this PC'; $U.RailSub.Text = "From $($m.computer), saved $(([datetime]$m.saved).ToString('d MMM yyyy, HH:mm'))"
    $S.Looking = $true; Set-Tabs; Show-Page 'PageMain'
    Start-Work '' 'Get-PMNewPcInfo' @{ OldApps = @($m.items | Where-Object kind -eq 'winget' | ForEach-Object ref) } -Quiet {
        param($r)
        $S.Looking = $false; if ($S.Mode -ne 'new' -or -not $r.Result) { return }
        $S.Bulk = $true
        $S.Rows.remove = @($r.Result.Removable | Sort-Object @{ e = { [array]::IndexOf(@('Often unwanted', 'Everything else', 'Also on your old PC'), $_.section) } }, name | ForEach-Object { New-Row $_ $false })
        foreach ($a in $S.Rows.apps) { if ($a.Data.kind -eq 'winget' -and $a.Data.ref -in $r.Result.Installed) { $a.State = 'Already here'; $a.On = $false } }
        $S.Bulk = $false
        if ((Get-Tab) -eq 'remove') { Show-Tab } else { Update-Totals }
    }
    if ($m.user -ne (Split-Path $env:USERPROFILE -Leaf)) { [void](Show-Message "Your user folder was called ""$($m.user)"" on the old PC and is called ""$(Split-Path $env:USERPROFILE -Leaf)"" here.`n`nFiles go to the right place, but some apps remember the old folder name inside their settings and may need fixing by hand.") }
}
function Start-Restore($Rows) {
    $Rows = @($Rows); $pw = $U.Pw1.Password
    if ($S.Job) { [void](Show-Message 'Still looking at the apps on this PC. Try again in a few seconds.'); return }
    if ($pw) { if (-not (Test-PMPassword $S.Manifest.package $pw)) { [void](Show-Message 'That is not the password for this backup.' 'OK' 'Warning'); return } }
    elseif (@($Rows | Where-Object { Get-Field $_.Data 'secret' $false }).Count) { [void](Show-Message 'Some ticked items are private. Type the backup password at the bottom, or untick them.' 'OK' 'Warning'); return }
    elseif (Test-Private $Rows) { if ((Show-Message "Without the password, private files inside these folders, such as .env files and keys, are left out.`n`nCarry on?" 'YesNo' 'Question') -ne 'Yes') { return } }
    Start-Work 'Setting up this PC' 'Invoke-PMRestore' @{ Package = $S.Manifest.package; Items = @($Rows | ForEach-Object Data); Password = $pw; Move = [bool]$S.Manifest.received } ${function:Complete-Change}
}
function Complete-Change($r) {
    if ($r.Error) { Update-Applied; Show-Finish 'Stopped before the end' "$($r.Error) What was finished stays. You can run it again."; return }
    $x = $r.Result; $bad = @($x.Failed)
    foreach ($g in $MainTabs + 'remove') { foreach ($row in @($S.Rows[$g])) { if (-not $row) { continue }; $f = $bad | Where-Object id -eq $row.Id | Select-Object -First 1; if ($f) { $row.Note = $f.text } } }
    Update-Applied
    $t = $(if ($bad.Count) { "$($x.Ok) done, $($bad.Count) not" } else { "$($x.Ok) done" })
    $sub = $(if ($bad.Count) { 'The reasons are below and next to each item in the list.' } else { 'Some settings only show after you sign out and back in.' })
    if ($x.FileProblems) { $sub += " $($x.FileProblems) single files could not be written; see below." }
    Show-Finish $t $sub -Explorer
}
function Start-Remove {
    $rows = @(Get-Ticked 'remove'); if ($S.Job) { return }
    $l = ($rows | Select-Object -First 25 | ForEach-Object { "  $($_.Name)" }) -join "`n"; if ($rows.Count -gt 25) { $l += "`n  and $($rows.Count - 25) more" }
    if ((Show-Message "Remove these $($rows.Count) apps from this PC?`n`n$l`n`nTheir data may be removed too." 'YesNo' 'Warning') -ne 'Yes') { return }
    Start-Work 'Removing apps' 'Invoke-PMRemove' @{ Items = @($rows | ForEach-Object Data) } {
        param($r)
        if ($r.Result) { $bad = @($r.Result.Failed | ForEach-Object id); $S.Rows.remove = @($S.Rows.remove | Where-Object { -not $_.On -or $_.Id -in $bad }); Show-Tab }
        Complete-Change $r; $U.BtnExplorer.Visibility = 'Collapsed'
    }
}
function Select-Folder($Text) {
    $d = New-Object Windows.Forms.FolderBrowserDialog; $d.Description = $Text; $d.ShowNewFolderButton = $true
    if ($d.ShowDialog() -eq 'OK') { $d.SelectedPath }
}

# ---------- straight from PC to PC ----------
$RecvTimer = New-Object Windows.Threading.DispatcherTimer; $RecvTimer.Interval = [TimeSpan]::FromSeconds(1)
$RecvTimer.Add_Tick({
    $r = $S.Receive; if (-not $r) { $RecvTimer.Stop(); return }
    try { $open = Test-PMReceive $r } catch { $RecvTimer.Stop(); $S.Receive = $null; Show-Page 'PageStart'; [void](Show-Message $_.Exception.Message 'OK' 'Warning'); return }
    if (-not $open) { return }
    if ($U.RecvBox.Visibility -ne 'Visible' -and -not $S.Arrived) { Show-Receiving }
    $pkg = Find-PMArrived $r
    if ($pkg -and $pkg -ne $S.Arrived) {
        $S.Arrived = $pkg; $U.RecvBox.Visibility = 'Collapsed'; $U.BtnRecvOpen.Visibility = 'Visible'
        $U.RecvTitle.Text = 'Everything has arrived'; $U.RecvSub.Text = 'This closes the connection and shows you the list. Nothing goes into place until you say so.'
    }
})
function Show-Receiving {
    $U.RecvTitle.Text = 'Ready to receive'; $U.RecvBox.Visibility = 'Visible'
    $U.RecvSub.Text = "On the old PC, open PC Mover, choose ""This is my old PC"", then ""Send to the new PC"", and type these. Files arrive in $($S.Receive.Folder), which has $(Format-PMSize (Get-PMDriveInfo $S.Receive.Folder).Free) free."
    $U.RecvCode.Text = $S.Receive.Code; $U.RecvAddr.Children.Clear()
    $list = @(Get-PMAddresses)
    foreach ($a in $list) {
        $t = New-Object Windows.Controls.TextBlock; $n = New-Object Windows.Documents.Run "$($a.Address)  "; $n.FontSize = 30; $n.FontFamily = 'Consolas'
        [void]$t.Inlines.Add($n); [void]$t.Inlines.Add((New-Object Windows.Documents.Run $a.Text)); [void]$U.RecvAddr.Children.Add($t)
    }
    if (-not $list) { $U.RecvSub.Text = 'This PC is not connected to anything. Plug in a cable between the two PCs or join the same Wi-Fi, then start again.' }
    elseif (-not ($list | Where-Object { -not $_.Wifi })) { $U.RecvSub.Text += "`n`nThis is Wi-Fi. With a lot of data, a network cable between the two PCs is much faster. Plug it in, then stop and start again." }
}
function Start-Receiving {
    try { $S.Receive = Start-PMReceive (Get-PMReceiveFolder) } catch { [void](Show-Message $_.Exception.Message 'OK' 'Warning'); return }
    $S.Arrived = ''; $U.RecvTitle.Text = 'Getting ready'; $U.RecvSub.Text = ''; $U.RecvBox.Visibility = 'Collapsed'; $U.BtnRecvOpen.Visibility = 'Collapsed'
    [PCMover.Disk]::KeepAwake($true); Show-Page 'PageRecv'; $RecvTimer.Start()
}
function Stop-Receiving { $RecvTimer.Stop(); if ($S.Receive) { Stop-PMReceive $S.Receive; $S.Receive = $null }; [PCMover.Disk]::KeepAwake($false) }
function Connect-NewPc {
    $w = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $AppDir 'connect.xaml'))); $w.Owner = $Win
    $w.FindName('Yes').Add_Click({
        [Windows.Input.Mouse]::OverrideCursor = 'Wait'
        try { $a = $w.FindName('Addr').Text; $S.Share = Connect-PMNewPc $a $w.FindName('Code').Text; $S.Dest = $S.Share; $S.Link = Get-PMLink $a; $w.DialogResult = $true }
        catch { $w.FindName('Why').Text = $_.Exception.Message } finally { [Windows.Input.Mouse]::OverrideCursor = $null }
    })
    if ($S.NoDialog) { return $w }
    if ($w.ShowDialog()) { Update-Totals }
}
function Set-CompanionPreset {
    $S.Bulk = $true
    foreach ($g in 'apps', 'configs', 'settings') { foreach ($r in $S.Rows[$g]) { $r.On = $r.Data.kind -eq 'wsl' } }
    $S.Bulk = $false; $U.Tabs.SelectedIndex = 0; Update-Totals
    [void](Show-Message "Apps, app settings and Windows settings are now unticked, for a tool such as PCmover or EaseUS to move.`n`n1. Run that tool first. In it, untick the folders that are ticked here, or they get copied twice.`n2. Then use this app for your folders, code, virtual machines and data partition.`n`nIf that tool misses an app's settings, tick them again on the App settings tab.")
}

# ---------- events ----------
$U.BtnRecv.Add_Click({ Start-Receiving })
$U.BtnRecvStop.Add_Click({ Stop-Receiving; Show-Page 'PageStart' })
$U.BtnRecvOpen.Add_Click({ $p = $S.Arrived; Stop-Receiving; Open-Backup $p })
$U.BtnSend.Add_Click({ Connect-NewPc })
$U.BtnPreset.Add_Click({ Set-CompanionPreset })
$U.BtnOld.Add_Click({ Start-Scan })
$U.BtnNew.Add_Click({
    $beside = Split-Path $AppDir
    if (Test-Path -LiteralPath (Join-Path $beside 'manifest.json')) { Open-Backup $beside; return }
    $p = Select-Folder 'Open the backup folder. Its name starts with "PC Mover - ".'; if ($p) { Open-Backup $p }
})
$U.BtnHome.Add_Click({ if (-not $S.Job) { $S.Mode = ''; $S.Rows = @{}; $U.Pw1.Clear(); $U.Pw2.Clear(); Show-Page 'PageStart' } })
$U.Tabs.Add_SelectionChanged({ if (-not $S.Bulk) { Show-Tab } })
$U.Find.Add_TextChanged({ $q = $U.Find.Text; if ($S.View) { $S.View.Filter = $(if ($q) { [Predicate[object]] { param($r) ("$($r.Name) $($r.Detail)").IndexOf($U.Find.Text, [StringComparison]::OrdinalIgnoreCase) -ge 0 } } else { $null }) } })
$setAll = { param($v) $S.Bulk = $true; foreach ($r in $S.View) { $r.On = $v }; $S.Bulk = $false; Update-Totals }
$U.BtnAll.Add_Click({ & $setAll $true }); $U.BtnNone.Add_Click({ & $setAll $false })
$U.BtnDest.Add_Click({ $p = Select-Folder 'Where should the backup go? Pick your USB drive or a folder.'; if ($p) { Set-Destination $p } })
$U.NoKeys.Add_Click({ $on = -not $U.NoKeys.IsChecked; $U.Pw1.IsEnabled = $on; $U.Pw2.IsEnabled = $on })
$U.BtnGo.Add_Click({ if ($S.Mode -eq 'old') { Start-Save } elseif ((Get-Tab) -eq 'remove') { Start-Remove } else { Start-Restore (Get-Ticked $MainTabs) } })
$U.List.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler] {
    param($src, $e)
    $b = $e.OriginalSource; if ($b -isnot [Windows.Controls.Button]) { return }
    $row = $b.DataContext
    if ($b.Tag -eq 'link') { if ("$($row.Data.link)" -match '^https?://') { Start-Process $row.Data.link }; return }
    if ($S.Job) { [void](Show-Message 'Still looking at the apps on this PC. Try again in a few seconds.'); return }
    if ($row.Action -eq 'Undo') { Start-Work "Undoing $($row.Name)" 'Invoke-PMPutBack' @{ Items = @($row.Data) } ${function:Complete-Change} } else { Start-Restore @($row) }
})
$U.BtnStop.Add_Click({ if ($S.Job) { $S.Job.Sync.Cancel = $true; $U.BtnStop.IsEnabled = $false; $U.WorkTitle.Text = 'Stopping' } })
$U.BtnBack.Add_Click({ Show-Page 'PageMain'; Update-Totals })
$U.BtnReport.Add_Click({ if ($S.Report) { Start-Process $S.Report } })
$U.BtnExplorer.Add_Click({ if ((Show-Message 'The taskbar disappears for a moment and open folder windows close. Go ahead?' 'YesNo' 'Question') -eq 'Yes') { Stop-Process -Name explorer -Force; Start-Sleep 2; if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer } } })
$Win.Add_Closing({ param($src, $e)
    if ($S.Job -and -not $S.Job.Quiet) {
        if ((Show-Message 'Still working. Stop and close?' 'YesNo' 'Question') -ne 'Yes') { $e.Cancel = $true; return }
        $S.Job.Sync.Cancel = $true; $t = [Diagnostics.Stopwatch]::StartNew(); while (-not $S.Job.Sync.Done -and $t.Elapsed.TotalSeconds -lt 15) { Start-Sleep -Milliseconds 100 }
    } })
$Win.Add_Closed({ Stop-Receiving; if ($S.Share) { Disconnect-PMNewPc $S.Share } })
$Win.Dispatcher.Add_UnhandledException({ param($src, $e) $e.Handled = $true; [void](Show-Message "Something went wrong: $($e.Exception.Message)$(if ($env:PCMOVER_DEBUG) { "`n" + $e.Exception.ErrorRecord.ScriptStackTrace })" 'OK' 'Error') })

if (-not $NoShow) {
    # Run from the backup folder on another PC: go straight to setting up.
    $beside = Split-Path $AppDir
    if (Test-Path -LiteralPath (Join-Path $beside 'manifest.json')) { try { if ((Open-PMPackage $beside).computer -ne $env:COMPUTERNAME) { $Win.Add_ContentRendered({ if (-not $S.Mode) { Open-Backup (Split-Path $AppDir) } }) } } catch { } }
    [void]$Win.ShowDialog()
}
