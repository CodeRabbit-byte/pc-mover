# PC Mover

[![Tests](https://github.com/CodeRabbit-byte/pc-mover/actions/workflows/test.yml/badge.svg)](https://github.com/CodeRabbit-byte/pc-mover/actions/workflows/test.yml)

Saves your folders, app settings, app list and Windows settings from one Windows PC and sets up another one with the parts you pick.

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

## Good to know

- Apps are installed fresh through winget, not copied. Apps winget does not have are listed under **Do by hand** with a link.
- Files whose names look like keys, tokens or wallets go into `vault.bin`, encrypted with your password. The check is by name, so a password typed into an ordinary note is not caught. Everything else is saved as normal files. Keep the drive safe, and be careful about uploading it to a cloud.
- Without the password the vault cannot be opened by anyone. With it, `app/unlock_vault.py` opens the vault on any computer, even without this app.
- `node_modules` folders and app caches are left out. Run `npm install` in a project to get them back.
- Saved browser passwords, Wi-Fi passwords, default apps and taskbar pins do not move.
- What was replaced on the new PC is kept in `%LOCALAPPDATA%\PC Mover\replaced`. Delete that folder when you are happy.

## What is in here

| File | What it does |
| --- | --- |
| `Start PC Mover.cmd` | Opens the app |
| `app/PCMover.ps1`, `app/ui.xaml` | The window |
| `app/Engine.psm1` | Scanning, saving, putting back, installing and removing |
| `app/Native.cs` | Fast folder scan and the encrypted vault |
| `app/catalog.json` | Rules: which folders to skip, what counts as private, which Windows settings exist |
| `app/unlock_vault.py` | Opens the vault without the app |

To add a Windows setting, add an entry under `settings` in `catalog.json`.

## Tests

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Test-Engine.ps1

GitHub runs these on every push:

- `Test-Engine.ps1` saves and restores between two pretend PCs in a temp folder.
- `check_package.py` opens that backup in a Linux container, with code that shares nothing with the app.
- `Test-Install.ps1` installs and removes a real app and edits the hosts file. It refuses to run anywhere else.

`tests\Show-Screens.ps1 -Out <folder>` clicks through the real window on your own PC and saves pictures. The pictures show your folder names, so do not commit them.
