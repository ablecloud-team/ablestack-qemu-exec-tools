# AbleStack CloudInit Automator (Windows MSI)

This directory contains the WiX v4 project to build a Windows MSI that
installs an **unattended Phase1/Phase2 runner**, resilient to shell termination
and safe for automated imaging workflows.

## Directory layout

```text
windows/
  msi/
    Product.wxs                 # WiX v4 product definition (features, dirs, registry, scheduled task)
    build-msi.bat               # One-shot build using WiX v4 on Windows cmd
    build-msi.ps1               # PowerShell build script (WiX v4)
    SourceDir/
      phase-runner.ps1          # Phase orchestrator (SYSTEM), auto-resume, logs, Sysprep optional
      assets/
        cloudbase-init.conf             # (copied from repo/uploads) deployed alongside
        cloudbase-init-unattend.conf    # (copied from repo/uploads)
        unattend-server2025.xml         # (copied from repo/uploads)
        unattend-windows11.xml          # (copied from repo/uploads)
        install_cloudbase_init.ps1      # (copied from repo/uploads)
```

## What gets installed

- `C:\Program Files\AbleStack\CloudInit\phase-runner.ps1`
- Optional assets under the same folder (reference configs/scripts)
- Registry seed: `HKLM\SOFTWARE\AbleStack\CloudInit\Phase = "1"`
- Scheduled Task: **AbleStack-CloudInit-PhaseRunner**
  - Triggers: Boot + Logon (30s delay)
  - Runs as `SYSTEM`
  - Command: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "phase-runner.ps1" -SysprepAfterPhase2`

Logs are written to `C:\ProgramData\AbleStack\CloudInit\Logs\phase-runner_*.log`

## Build

1. Install **WiX Toolset v4** and put `wix` on PATH.
2. From `windows\msi` run `build-msi.bat` or `powershell.exe -File .\build-msi.ps1`.

The build writes `out\ablestack-qemu-exec-tools-<version>-<release>-<git-hash>.msi`.
It verifies the SHA-256 of `..\cloudbase-init\CloudbaseInitSetup_x64.msi`
and embeds that installer, its `.sha256` file, and the shared verifier. Phase 2
uses the same verifier before invoking Windows Installer.

## Customize Phase1/Phase2

Edit `SourceDir\phase-runner.ps1`:
- `Invoke-Phase1`: pre-clean, Appx removal, prerequisites, then sets Phase=2 and requests reboot.
- `Invoke-Phase2`: post-config steps; on success sets Phase=Done and (optionally) runs Sysprep.
- Both phases are **idempotent** and **heavily logged**.

## Cloudbase-Init package

The bundled vendor installer is [Cloudbase-Init 1.1.6 x64](https://www.cloudbase.it/downloads/CloudbaseInitSetup_1_1_6_x64.msi).
To update the vendor version,
replace the installer in `windows/cloudbase-init` and update its SHA-256 file
together. The phase runner starts the bundled installer after the Windows guest
reboots.
