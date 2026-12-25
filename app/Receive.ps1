# Runs as administrator on the NEW PC while it receives. Opens one encrypted shared folder for one
# temporary account, waits, then removes the share, the account and the firewall rule again.
param([Parameter(Mandatory)][string]$Job)
$ErrorActionPreference = 'Stop'
$j = [IO.File]::ReadAllText($Job) | ConvertFrom-Json
Remove-Item -LiteralPath $Job -Force      # it holds the code
$user = 'pcmover'; $share = 'PCMover$'; $rule = 'PC Mover (temporary)'

function Close-Door {
    Get-SmbShare -Name $share -ErrorAction SilentlyContinue | Remove-SmbShare -Force -ErrorAction SilentlyContinue
    Get-LocalUser -Name $user -ErrorAction SilentlyContinue | Where-Object Description -eq $rule | Remove-LocalUser -ErrorAction SilentlyContinue
    Get-NetFirewallRule -DisplayName $rule -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
}
function Send-Answer($Text) { [IO.File]::WriteAllText("$($j.ready).new", $Text); Move-Item -LiteralPath "$($j.ready).new" -Destination $j.ready -Force }

try {
    Close-Door    # left over if the PC lost power last time
    if (Get-LocalUser -Name $user -ErrorAction SilentlyContinue) { throw "This PC already has its own account called $user." }
    $pw = ConvertTo-SecureString $j.code -AsPlainText -Force
    $u = New-LocalUser -Name $user -Password $pw -Description $rule -AccountExpires (Get-Date).AddDays(3) -UserMayNotChangePassword
    [void](New-Item -ItemType Directory -Force $j.folder)
    # Only you, Windows and the temporary account can open the folder.
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($g in @($j.sid, 'FullControl'), @('S-1-5-18', 'FullControl'), @('S-1-5-32-544', 'FullControl'), @($u.SID.Value, 'Modify')) {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule ((New-Object Security.Principal.SecurityIdentifier $g[0]), $g[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    Set-Acl -LiteralPath $j.folder -AclObject $acl
    [IO.File]::WriteAllText((Join-Path $j.folder 'received.json'), '{"received":true}')
    if ((Get-Service LanmanServer).Status -ne 'Running') { Start-Service LanmanServer }
    [void](New-SmbShare -Name $share -Path $j.folder -FullAccess "$env:COMPUTERNAME\$user" -EncryptData $true -CachingMode None)
    [void](New-NetFirewallRule -DisplayName $rule -Direction Inbound -Protocol TCP -LocalPort 445 -RemoteAddress LocalSubnet -Action Allow -Profile Any)
    Send-Answer '{"ok":true}'
    while (-not (Test-Path -LiteralPath $j.stop) -and (Get-Process -Id $j.parent -ErrorAction SilentlyContinue)) { Start-Sleep -Milliseconds 500 }
}
catch { Send-Answer (ConvertTo-Json @{ ok = $false; error = $_.Exception.Message }) }
finally { Close-Door; Remove-Item -LiteralPath $j.stop -Force -ErrorAction SilentlyContinue }
