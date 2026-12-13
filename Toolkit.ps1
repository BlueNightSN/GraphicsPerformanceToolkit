param([switch]$SmokeTest)

# Writes a timestamped result to the on-screen and persistent history.
function Write-Activity([string]$Message) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $Message"
    $history.AppendText($line + [Environment]::NewLine)
    if (!$SmokeTest) { Add-Content -LiteralPath $script:LogFile -Value $line }
}

# Asks the operator to confirm a system change.
function Confirm-Change([string]$Message) {
    [Windows.Forms.MessageBox]::Show($form, $Message, $form.Text, 'YesNo', 'Warning', 'Button2') -eq 'Yes'
}

# Adds a button with error reporting for its action.
function Add-Button($Page, [string]$Label, [scriptblock]$Action) {
    $button = New-Object Windows.Forms.Button
    $button.Text = $Label
    $button.AutoSize = $true
    $button.Height = 36
    $button.Tag = $Action
    $button.Add_Click({
        param($sender, $eventArgs)
        $form.UseWaitCursor = $true
        try { & $sender.Tag } catch {
            $history.AppendText("Failed: $_" + [Environment]::NewLine)
            [void][Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, $form.Text, 'OK', 'Error')
        } finally { $form.UseWaitCursor = $false }
    })
    $Page.Bar.Controls.Add($button)
}

# Creates a tab with an expandable main area and a wrapping button bar.
function New-Page([string]$Title, $Content) {
    $page = New-Object Windows.Forms.TabPage($Title)
    $layout = New-Object Windows.Forms.TableLayoutPanel
    $layout.Dock = 'Fill'
    $layout.Padding = New-Object Windows.Forms.Padding(12)
    $layout.ColumnCount = 1
    $layout.RowCount = 2
    [void]$layout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Percent', 100)))
    [void]$layout.RowStyles.Add((New-Object Windows.Forms.RowStyle('AutoSize')))
    $bar = New-Object Windows.Forms.FlowLayoutPanel
    $bar.Dock = 'Fill'
    $bar.AutoSize = $true
    $Content.Dock = 'Fill'
    $layout.Controls.Add($Content, 0, 0)
    $layout.Controls.Add($bar, 0, 1)
    $page.Controls.Add($layout)
    $tabs.TabPages.Add($page)
    @{ Bar = $bar }
}

# Creates an accessible details list with explicitly sized columns.
function New-DetailsList($Columns) {
    $list = New-Object Windows.Forms.ListView
    $list.View = 'Details'
    $list.FullRowSelect = $true
    $list.MultiSelect = $false
    $list.HideSelection = $false
    foreach ($column in $Columns.GetEnumerator()) { [void]$list.Columns.Add($column.Key, $column.Value) }
    $list
}

# Rescans installed NVIDIA and AMD display drivers.
function Update-GraphicsList {
    $graphics.Items.Clear()
    foreach ($driver in Get-GraphicsDrivers) {
        $row = $graphics.Items.Add($driver.DeviceName)
        [void]$row.SubItems.Add($driver.DriverVersion)
        [void]$row.SubItems.Add($driver.InfName)
        $row.Tag = $driver
    }
    if ($graphics.Items.Count) { $graphics.Items[0].Selected = $true }
    else { Write-Activity 'No NVIDIA or AMD display driver found.' }
}

# Returns the graphics adapter currently selected in the list.
function Get-SelectedAdapter {
    if (!$graphics.SelectedItems.Count) { throw 'Select a graphics adapter first.' }
    $graphics.SelectedItems[0].Tag
}

# Scans current Windows settings and marks each active tweak.
function Update-PerformanceList {
    $activeCount = 0
    $unknownCount = 0
    foreach ($row in $settings.Items) {
        try {
            $row.Checked = [bool](Test-TweakActive $row.Tag)
            $row.SubItems[1].Text = if ($row.Checked) { 'Active' } else { 'Inactive' }
            if ($row.Checked) { $activeCount++ }
        } catch {
            $row.Checked = $false
            $row.SubItems[1].Text = 'Unknown'
            $unknownCount++
            Write-Activity "$($row.Tag.Label) scan failed: $_"
        }
    }
    Write-Activity "Settings scan complete. Active: $activeCount. Unknown: $unknownCount."
}

# Applies or restores checked settings and logs each result.
function Invoke-SelectedTweaks([switch]$Undo) {
    $selected = @($settings.CheckedItems | ForEach-Object Tag)
    if (!$selected.Count) { throw 'Check at least one setting first.' }
    $mode = if ($Undo) { 'Undo' } else { 'Apply' }
    if (!(Confirm-Change "$mode $($selected.Count) selected setting(s)?")) { return }
    if (!$Undo) {
        New-RecoveryPoint -AllowSessionCheckpoint
        Write-Activity 'Restore point verified.'
    }
    foreach ($tweak in $selected) {
        try {
            if ($Undo) {
                if (!$script:State.Contains($tweak.Id)) { Write-Activity "$($tweak.Label) | No saved setting"; continue }
                Undo-Tweak $tweak
            } else { Apply-Tweak $tweak }
            Write-Activity "$($tweak.Label) | $mode complete"
        } catch { Write-Activity "$($tweak.Label) | Failed: $_" }
    }
}

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
. (Join-Path $PSScriptRoot 'SystemActions.ps1')
$tweaks = & (Join-Path $PSScriptRoot 'Tweaks.ps1')
$script:State = [ordered]@{}
$script:DataDir = Join-Path $env:LOCALAPPDATA 'GraphicsPerformanceToolkit'
$script:StateFile = Join-Path $script:DataDir 'settings.json'
$script:LogFile = Join-Path $script:DataDir 'activity.log'
$mutex = New-Object Threading.Mutex($false, 'Local\GraphicsPerformanceToolkit')
$ownsLock = $false
try {
    if (!$SmokeTest) {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            $hostPath = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
            Start-Process $hostPath -Verb RunAs -ArgumentList ('-NoProfile -STA -File "' + $PSCommandPath + '"')
            return
        }
        try { $ownsLock = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsLock = $true }
        if (!$ownsLock) { throw 'The toolkit is already open.' }
        New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null
        if (Test-Path -LiteralPath $script:StateFile) {
            $saved = Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json
            foreach ($property in $saved.PSObject.Properties) { $script:State[$property.Name] = $property.Value }
        }
    }

    $form = New-Object Windows.Forms.Form
    $form.Text = 'Graphics & Performance Toolkit'
    $form.Size = New-Object Drawing.Size(1120, 620)
    $form.MinimumSize = New-Object Drawing.Size(850, 470)
    $form.StartPosition = 'CenterScreen'
    $form.Font = New-Object Drawing.Font('Segoe UI', 10)
    $tabs = New-Object Windows.Forms.TabControl
    $tabs.Dock = 'Fill'
    $form.Controls.Add($tabs)

    $settings = New-DetailsList ([ordered]@{ Setting = 290; Status = 95; 'What changes' = 660 })
    $settings.CheckBoxes = $true
    foreach ($tweak in $tweaks) {
        $row = $settings.Items.Add($tweak.Label)
        [void]$row.SubItems.Add('Unscanned')
        [void]$row.SubItems.Add($tweak.Detail)
        $row.Tag = $tweak
    }
    $performance = New-Page 'Performance' $settings
    Add-Button $performance 'Scan current settings' { Update-PerformanceList }
    Add-Button $performance 'Apply checked' { Invoke-SelectedTweaks }
    Add-Button $performance 'Undo checked' { Invoke-SelectedTweaks -Undo }
    Add-Button $performance 'Disk Cleanup' { Start-Process cleanmgr.exe }
    Add-Button $performance 'Temporary files' { Start-Process 'ms-settings:storagesense' }

    $graphics = New-DetailsList ([ordered]@{ 'Graphics adapter' = 470; 'Driver version' = 180; 'Driver package' = 180 })
    $driverPage = New-Page 'Graphics drivers' $graphics
    Add-Button $driverPage 'Refresh' { Update-GraphicsList }
    Add-Button $driverPage 'Find official driver' {
        $driver = Get-SelectedAdapter
        if ($driver.DeviceID -match '^PCI\\VEN_10DE&') { Start-Process 'https://www.nvidia.com/en-us/drivers/' }
        else { Start-Process 'https://www.amd.com/en/support/download/drivers.html' }
    }
    Add-Button $driverPage 'Run downloaded installer' {
        $driver = Get-SelectedAdapter
        $picker = New-Object Windows.Forms.OpenFileDialog
        $picker.Filter = 'Windows installers (*.exe)|*.exe'
        try {
            if ($picker.ShowDialog($form) -eq 'OK' -and
                (Confirm-Change "Run this vendor installer for $($driver.DeviceName)? Confirm the compatible driver in the vendor wizard.")) {
                Write-Activity (Start-GraphicsInstaller $driver $picker.FileName)
                Update-GraphicsList
            }
        } finally { $picker.Dispose() }
    }
    Add-Button $driverPage 'Uninstall Graphics Driver' {
        $driver = Get-SelectedAdapter
        if (Confirm-Change "Uninstall $($driver.DeviceName) driver $($driver.DriverVersion)? The display may flicker or switch resolution. The app will back up the driver and verify a restore point first.") {
            Write-Activity ((Remove-GraphicsDriver $driver) -join [Environment]::NewLine)
            Update-GraphicsList
        }
    }
    Add-Button $driverPage 'AMD Cleanup Utility' {
        Start-Process 'https://www.amd.com/en/resources/support-articles/faqs/GPU-601.html'
    }

    $history = New-Object Windows.Forms.TextBox
    $history.Multiline = $true
    $history.ReadOnly = $true
    $history.ScrollBars = 'Vertical'
    $recovery = New-Page 'Recovery and history' $history
    Add-Button $recovery 'Create Restore Point' { New-RecoveryPoint; Write-Activity 'Restore point verified.' }
    Add-Button $recovery 'Open System Restore' { Start-Process rstrui.exe }
    Add-Button $recovery 'Open driver backups' {
        $path = Join-Path $script:DataDir 'Drivers'
        if (!(Test-Path -LiteralPath $path)) { throw 'No driver backups have been created yet.' }
        Start-Process explorer.exe -ArgumentList ('"' + $path + '"')
    }
    if ($SmokeTest) {
        Add-Button $recovery 'Smoke check' { Write-Activity 'Button callback verified' }
        $form.Show()
        $performance.Bar.Controls[0].PerformClick()
        if (@($settings.Items | Where-Object { $_.SubItems[1].Text -eq 'Unscanned' }).Count) { throw 'Scan left rows unchecked.' }
        $tabs.SelectedIndex = 2
        $recovery.Bar.Controls[3].PerformClick()
        if ($tabs.TabPages.Count -ne 3 -or $settings.Items.Count -ne $tweaks.Count -or $history.Text -notmatch 'Button callback verified') {
            throw 'UI smoke check failed.'
        }
        'UI smoke check passed.'
        return
    }
    if (Test-Path -LiteralPath $script:LogFile) { $history.Lines = @(Get-Content -LiteralPath $script:LogFile -Tail 300) }
    try { Update-GraphicsList } catch { Write-Activity "Driver scan failed: $_" }
    [void]$form.ShowDialog()
} finally {
    if ($form) { $form.Dispose() }
    if ($ownsLock) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
