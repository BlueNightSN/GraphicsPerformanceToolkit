# Graphics & Performance Toolkit

A Windows 11 desktop app for selected performance settings, NVIDIA and AMD display drivers, and Windows recovery. It uses Windows PowerShell 5.1 and WinForms.

Run **Launch.cmd** and approve the administrator prompt. Check only the settings you want to apply. Use **Undo checked** to restore their saved values. Windows cleanup tools have their own confirmation and recovery behavior.

The graphics tab lists installed NVIDIA and AMD adapters and links to official driver downloads. Use **Run downloaded installer** to install, update, or reinstall using a compatible vendor package. The app verifies its digital signature before starting the vendor wizard. Uninstall exports the selected OEM package before removal and leaves a copy in the driver backups folder. Windows may install a replacement automatically. AMD Cleanup Utility opens AMD's own support page.

Applying tweaks and uninstalling drivers require a verified System Restore checkpoint. Enable System Protection first. The app can reuse its verified checkpoint for 30 minutes within the same session. Windows may throttle checkpoint creation when a checkpoint already exists from the past 24 hours. Settings snapshots, activity and driver exports are stored under %LOCALAPPDATA%\GraphicsPerformanceToolkit.

## Verify the UI

Run the following in Windows PowerShell. The smoke check builds all tabs and runs a UI callback without applying any tweaks.

    powershell.exe -NoProfile -STA -File .\Toolkit.ps1 -SmokeTest


## License

Released under the [MIT License](LICENSE).
