# bulkInstaller

Fresh Windows machine setup script.

## Before running

1. Install git: `winget install --id Git.Git -e`
2. Clone: `git clone https://github.com/HelloWNW/bulkInstallerForWin`
3. Drop WireGuard `*.conf` files into `./wireguard/`
4. Drop `*.rdp` files into `./RDP/`

## Run

Open PowerShell as Administrator:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\bulkInstaller.ps1
```
