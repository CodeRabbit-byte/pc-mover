# PC Mover

[![Tests](https://github.com/CodeRabbit-byte/pc-mover/actions/workflows/test.yml/badge.svg)](https://github.com/CodeRabbit-byte/pc-mover/actions/workflows/test.yml)

Saves your folders, app settings, app list and Windows settings from one Windows PC and sets up another one with the parts you pick. It can use a USB drive, or send everything straight from the old PC to the new one.

## Get it

Press **Code**, then **Download ZIP**, and unzip it. It needs Windows 11 and nothing else: it runs on the PowerShell that comes with Windows.

## Old PC

1. Double-click **Start PC Mover.cmd**, then **This is my old PC**. The scan takes about a minute.
2. Go through the tabs and untick what you do not want.
3. Close your browser and other apps, so their files can be copied.
4. Choose a USB drive (exFAT or NTFS), set a password for private files, and press **Save**.
5. Open the report. Do everything under "Things only you can do" before you erase this PC.

Running it again to the same place only copies what changed.

## New PC

1. Open the folder `PC Mover - <old PC name>` on the drive and double-click **Start PC Mover.cmd**.
2. Tick what you want and type the password. Press **Put on this PC**.
3. On **Windows settings** and **App settings**, each line has **Apply** and **Undo**, so you can switch it on and off.
4. On **Remove apps**, tick what you do not want and remove it.

Do not run it as administrator. That can put everything into the wrong user's folder. Windows asks when an installer needs permission.

## Straight from PC to PC

Best for a lot of data, because it is copied once instead of on and off a drive.

1. Connect the two PCs: a network cable between them is fastest, then a cable from each to the same router, then Wi-Fi. Use the PCs' charger so they do not sleep.
2. On the new PC, open PC Mover and choose **This is my new PC, and the old one is right here**. Windows asks for administrator permission once. It shows an address and a code.
3. On the old PC, scan, press **Send to the new PC**, and type the address and code. Then press **Send**.
4. When it has arrived, the new PC asks what to put into place. Large folders are moved, not copied again.

While it receives, the new PC has one encrypted shared folder that only opens with the code. The share, its account and its firewall rule are removed when you stop or close the app. A company PC may block this; use a USB drive there.

## Together with PCmover, EaseUS or another tool

Those tools try to move installed programs. PC Mover moves the rest: code, virtual machines and data partitions.

1. Run the other tool first, and untick your code, virtual machines and data partition in it.
2. In PC Mover on the old PC, press **Another tool moves my programs**. That unticks apps and settings.
3. Send or save the rest.

## Virtual machines and data partitions

- Each VMware or VirtualBox machine has its own line. Shut it down first: a copy of a running or suspended machine may not start.
- Install VMware or VirtualBox on the new PC, then open the `.vmx` or `.vbox` file. If VMware asks, answer that you moved it.
- Every other drive letter is listed, with the loose files at its top. If the new PC has no such drive, those folders go into `From drive D` in your user folder.

## Good to know

- Apps are installed fresh through winget, not copied. Apps winget does not have are listed under **Do by hand** with a link.
- Files whose names look like keys, tokens or wallets go into `vault.bin`, encrypted with your password. The check is by name, so a password typed into an ordinary note is not caught. Everything else is saved as normal files. Keep the drive safe, and be careful about uploading it to a cloud.
- Without the password the vault cannot be opened by anyone. With it, `app/unlock_vault.py` opens the vault on any computer, even without this app.
- Your own folders are copied exactly, with `.git` and `node_modules`. Only app caches are left out.
- Saved browser passwords, Wi-Fi passwords, default apps and taskbar pins do not move.
- What was replaced on the new PC is kept in `%LOCALAPPDATA%\PC Mover\replaced`. Delete that folder when you are happy.

## What is in here

| File | What it does |
| --- | --- |
| `Start PC Mover.cmd` | Opens the app |
| `app/PCMover.ps1`, `app/ui.xaml`, `app/connect.xaml` | The window |
| `app/Engine.psm1` | Scanning, saving, putting back, installing and removing |
| `app/Receive.ps1` | Opens and closes the shared folder on the new PC |
| `app/Native.cs` | Fast folder scan and the encrypted vault |
| `app/catalog.json` | Rules: which folders to skip, what counts as private, which Windows settings exist |
| `app/unlock_vault.py` | Opens the vault without the app |

To add a Windows setting, add an entry under `settings` in `catalog.json`.

## Tests

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Test-Engine.ps1

GitHub runs these on every push:

- `Test-Engine.ps1` saves and restores between two pretend PCs in a temp folder.
- `check_package.py` opens that backup in a Linux container, with code that shares nothing with the app.
- `Test-Install.ps1` installs and removes a real app and edits the hosts file.
- `Test-Network.ps1` sends a git repo and a 2.3 GB virtual disk through the real encrypted share and compares them.

The last two change the PC they run on, so they refuse to run anywhere but GitHub.

`tests\Show-Screens.ps1 -Out <folder>` clicks through the real window on your own PC and saves pictures. The pictures show your folder names, so do not commit them.
