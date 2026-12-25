# Opens the real window off to the side, clicks through it, and saves a picture of each screen.
# Backs up only one small folder it makes itself. Restores nothing.
param([Parameter(Mandatory)][string]$Out)
. (Join-Path (Split-Path $PSScriptRoot) 'app\PCMover.ps1') -NoShow
[void](New-Item -ItemType Directory -Force $Out)
# A message box would wait for ever here, so print it and answer Yes.
function Show-Message($Text, $Buttons = 'OK', $Icon = '') { [Console]::WriteLine("MESSAGE: $Text"); 'Yes' }
function Pump([scriptblock]$Until, [int]$Sec = 200) {
    $t = [Diagnostics.Stopwatch]::StartNew()
    do { $f = New-Object Windows.Threading.DispatcherFrame; [void]$Win.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::ApplicationIdle, [Action] { $f.Continue = $false }.GetNewClosure()); [Windows.Threading.Dispatcher]::PushFrame($f); Start-Sleep -Milliseconds 40 } until ((& $Until) -or $t.Elapsed.TotalSeconds -gt $Sec)
}
function Shot($Name) {
    $c = [Diagnostics.Stopwatch]::StartNew(); Pump { $c.ElapsedMilliseconds -gt 500 }.GetNewClosure()
    $w = [int]$Win.Content.ActualWidth; $h = [int]$Win.Content.ActualHeight
    $vb = New-Object Windows.Media.VisualBrush $Win.Content; $vb.ViewboxUnits = 'Absolute'; $vb.Viewbox = New-Object Windows.Rect 0, 0, $w, $h; $vb.Stretch = 'None'
    $dv = New-Object Windows.Media.DrawingVisual; $dc = $dv.RenderOpen(); $rect = New-Object Windows.Rect 0, 0, $w, $h
    $dc.DrawRectangle($Win.Background, $null, $rect); $dc.DrawRectangle($vb, $null, $rect); $dc.Close()
    $b = New-Object Windows.Media.Imaging.RenderTargetBitmap $w, $h, 96, 96, ([Windows.Media.PixelFormats]::Pbgra32); $b.Render($dv)
    $e = New-Object Windows.Media.Imaging.PngBitmapEncoder; $e.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($b))
    $s = [IO.File]::Create((Join-Path $Out "$Name.png")); $e.Save($s); $s.Close(); "shot $Name"
}
function Click($B) { $B.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent))) }
$Win.WindowStartupLocation = 'Manual'; $Win.Left = -3000; $Win.ShowInTaskbar = $false; $Win.ShowActivated = $false; $Win.Show()
Shot '1-start'
# The receiving page with made-up details, without opening anything.
$S.Receive = [pscustomobject]@{ Folder = 'C:\PC Mover incoming'; Code = 'abcd-efgh-jkmn-2345' }
$U.BtnRecvOpen.Visibility = 'Collapsed'; Show-Receiving; Show-Page 'PageRecv'; Shot '1-receive'; $S.Receive = $null
Click $U.BtnOld; Pump { $U.Bar.Value -gt 20 }; Shot '2-scan'
Pump { -not $S.Job }
for ($t = 0; $t -lt $U.Tabs.Items.Count; $t++) { $U.Tabs.SelectedIndex = $t; Shot "3-old-$($U.Tabs.SelectedItem.Tag)" }
$S.NoDialog = $true; $w = Connect-NewPc; $w.Owner = $null; $w.Left = -3000; $w.WindowStartupLocation = 'Manual'; $w.Show()
$w.FindName('Addr').Text = '127.0.0.1'; $w.FindName('Code').Text = 'aaaa-bbbb-cccc-dddd'; Click $w.FindName('Yes'); "wrong code or no receiver: $($w.FindName('Why').Text)"; $w.Close()
Click $U.BtnPreset; "preset leaves ticked: folders $(@(Get-Ticked 'folders').Count), configs $(@(Get-Ticked 'configs').Count), apps $(@(Get-Ticked 'apps').Count), settings $(@(Get-Ticked 'settings').Count)"; Shot '3-preset'
foreach ($g in 'apps', 'settings') { foreach ($r in $S.Rows[$g]) { $r.On = $true } }
"no destination: $(Get-SaveProblem)"
$dest = Join-Path $Out 'dest'; [void](New-Item -ItemType Directory -Force $dest); $S.Dest = $dest
"no password: $(Get-SaveProblem)"
$U.Pw1.Password = 'test password 1'; $U.Pw2.Password = 'x'; "mismatch: $(Get-SaveProblem)"; $U.Pw2.Password = 'test password 1'
# Save only settings and the app list, so the test is quick and small.
$S.Bulk = $true; foreach ($g in 'folders', 'configs') { foreach ($r in $S.Rows[$g]) { $r.On = $false } }; $S.Bulk = $false; Update-Totals
"ready: [$(Get-SaveProblem)]"
Click $U.BtnGo; Pump { -not $S.Job }; Shot '4-saved'
"save: $($U.WorkTitle.Text) / $($U.WorkSub.Text)"; $x = @{ Package = Join-Path $dest "PC Mover - $env:COMPUTERNAME" }
Click $U.BtnHome; $U.Pw1.Clear(); Open-Backup $x.Package; Shot '4-new-looking'
Pump { -not $S.Job }
for ($t = 2; $t -lt $U.Tabs.Items.Count; $t++) { $U.Tabs.SelectedIndex = $t; Shot "5-new-$($U.Tabs.SelectedItem.Tag)" }
$U.Tabs.SelectedIndex = 3; $U.Find.Text = 'taskbar'; Shot '6-find'
$U.Pw1.Password = 'wrong password'; Click $U.BtnGo; $U.Pw1.Password = ''
# Apply and undo one setting that is the same on both sides, so nothing really changes.
$row = $S.Rows.settings | Where-Object { $_.Data.ref -eq 'ext' }
$before = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced').HideFileExt
foreach ($want in 'Applied', '') {
    $U.Tabs.SelectedIndex = 3; $U.Find.Text = 'extensions'; $c = [Diagnostics.Stopwatch]::StartNew(); Pump { $c.ElapsedMilliseconds -gt 500 }
    $btn = New-Object Windows.Controls.Button; $btn.DataContext = $row; $btn.Tag = 'row'
    $U.List.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent, $btn))); Pump { -not $S.Job }
    if ($want) { Shot '7-applied' }
    "row button: state [$($row.State)] next [$($row.Action)] result [$($U.WorkTitle.Text)] as expected: $($row.State -eq $want)"; Click $U.BtnBack
}
"setting unchanged: $($before -eq (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced').HideFileExt)"
$Win.Close()
