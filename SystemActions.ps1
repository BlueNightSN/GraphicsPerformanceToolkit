# Reads the display adapters and the driver packages currently bound to them.
function Get-GraphicsDrivers {
    Get-CimInstance Win32_PnPSignedDriver -Filter "DeviceClass='DISPLAY'" |
        Where-Object { $_.DeviceID -match '^PCI\\VEN_(10DE|1002)&' }
}

# Starts a Windows utility and checks its exit status.
function Invoke-WindowsUtility($Name, [string[]]$Arguments) {
    $output = & $Name @Arguments 2>&1
    if ($LASTEXITCODE -notin @(0, 3010)) {
        throw "$Name failed ($LASTEXITCODE): $($output -join ' ')"
    }
    $output
}

# Creates a restore point and verifies Windows recorded a new checkpoint.
function New-RecoveryPoint([switch]$AllowSessionCheckpoint) {
    $existing = @(Get-ComputerRestorePoint -ErrorAction Stop)
    if ($AllowSessionCheckpoint -and $script:CheckpointTime -and
        (Get-Date) -lt $script:CheckpointTime.AddMinutes(30) -and
        $script:CheckpointId -in $existing.SequenceNumber) { return }
    $before = @($existing | ForEach-Object SequenceNumber)
    Checkpoint-Computer -Description 'Graphics and Performance Toolkit' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
    $created = Get-ComputerRestorePoint -ErrorAction Stop | Where-Object SequenceNumber -NotIn $before | Select-Object -First 1
    if (!$created) {
        throw 'Windows did not create a new restore point. Check System Protection and the Windows restore point frequency limit.'
    }
    $script:CheckpointId = $created.SequenceNumber
    $script:CheckpointTime = Get-Date
}

# Gets the active Windows power scheme identifier.
function Get-PowerScheme {
    $output = Invoke-WindowsUtility powercfg.exe @('/getactivescheme')
    $id = [regex]::Match(($output -join ' '), '[a-fA-F0-9]{8}-(?:[a-fA-F0-9]{4}-){3}[a-fA-F0-9]{12}').Value
    if (!$id) { throw 'Could not identify the active power scheme.' }
    $id
}

# Writes recovery data atomically before a system setting is changed.
function Save-TweakState {
    $temp = "$script:StateFile.tmp"
    $script:State | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temp -Encoding UTF8
    if (Test-Path -LiteralPath $script:StateFile) {
        [IO.File]::Replace($temp, $script:StateFile, [NullString]::Value)
    } else {
        [IO.File]::Move($temp, $script:StateFile)
    }
}

# Reads or sets the current user's Windows animation preference using the system API.
function Invoke-AnimationPreference([switch]$Write, [bool]$Enabled) {
    if (!('Toolkit.AnimationSettings' -as [type])) {
        Add-Type -Namespace Toolkit -Name AnimationSettings -MemberDefinition @"
        [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "SystemParametersInfoW", SetLastError = true)]
        public static extern bool Read(uint action, uint param, out int enabled, uint flags);

        [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "SystemParametersInfoW", SetLastError = true)]
        public static extern bool Write(uint action, uint param, System.IntPtr enabled, uint flags);
"@
    }
    if ($Write) {
        $ok = [Toolkit.AnimationSettings]::Write(0x1043, 0, [IntPtr][int]$Enabled, 3)
    } else {
        $current = 0
        $ok = [Toolkit.AnimationSettings]::Read(0x1042, 0, [ref]$current, 0)
    }
    if (!$ok) { throw (New-Object ComponentModel.Win32Exception) }
    if (!$Write) { [bool]$current }
}

# Reads Windows directly to see whether the given tweak is already active.
function Test-TweakActive($Tweak) {
    switch ($Tweak.Kind) {
        'Registry' {
            $key = Get-Item -LiteralPath $Tweak.Path -ErrorAction SilentlyContinue
            if (!$key -or $Tweak.Name -notin $key.GetValueNames()) { return $false }
            $key.GetValue($Tweak.Name) -eq $Tweak.Value
        }
        'Services' {
            $services = @(Get-Service -Name $Tweak.Names -ErrorAction SilentlyContinue)
            $services.Count -gt 0 -and @($services | Where-Object {
                $_.StartType -ne $Tweak.Start -or ($Tweak.Start -eq 'Disabled' -and $_.Status -ne 'Stopped')
            }).Count -eq 0
        }
        'Power' {
            $active = Get-PowerScheme
            $template = 'e9a42b02-d5df-448d-aa00-03f14749eb61'
            if ($active -eq $template -or ($script:State.Contains($Tweak.Id) -and
                $active -eq $script:State[$Tweak.Id].Original.Added)) { return $true }
            $scheme = (Invoke-WindowsUtility powercfg.exe @('/getactivescheme')) -join ' '
            $scheme -match '\(Ultimate Performance\)'
        }
        'Animations' { !(Invoke-AnimationPreference) }
        default { throw "Unknown tweak type: $($Tweak.Kind)" }
    }
}

# Records the original selected settings and applies one tweak.
function Apply-Tweak($Tweak) {
    if (!$script:State.Contains($Tweak.Id)) {
        $snapshot = switch ($Tweak.Kind) {
            'Registry' {
                $key = Get-Item -LiteralPath $Tweak.Path -ErrorAction SilentlyContinue
                $present = $null -ne $key -and $Tweak.Name -in $key.GetValueNames()
                $entry = @{ Exists = $present }
                if ($present) {
                    $entry.Value = $key.GetValue($Tweak.Name, $null, 'DoNotExpandEnvironmentNames')
                    $entry.Type = $key.GetValueKind($Tweak.Name).ToString()
                }
                $entry
            }
            'Services' {
                @(foreach ($name in $Tweak.Names) {
                    $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
                    if ($svc) {
                        $path = "HKLM:\SYSTEM\CurrentControlSet\Services\$name"
                        @{ Name = $name; Start = [string]$svc.StartType; Delayed = (Get-ItemPropertyValue $path DelayedAutoStart -ErrorAction SilentlyContinue); Running = ($svc.Status -eq 'Running') }
                    }
                })
            }
            'Animations' { Invoke-AnimationPreference }
            'Power' { @{ Previous = Get-PowerScheme; Added = [guid]::NewGuid().ToString() } }
        }
        $script:State[$Tweak.Id] = @{ Original = $snapshot }
        Save-TweakState
    }
    switch ($Tweak.Kind) {
        'Registry' {
            if (!(Test-Path -LiteralPath $Tweak.Path)) { New-Item -Path $Tweak.Path -Force | Out-Null }
            New-ItemProperty -LiteralPath $Tweak.Path -Name $Tweak.Name -PropertyType $Tweak.Type -Value $Tweak.Value -Force | Out-Null
        }
        'Services' {
            foreach ($entry in $script:State[$Tweak.Id].Original) {
                Set-Service -Name $entry.Name -StartupType $Tweak.Start
                if ($Tweak.Start -eq 'Disabled' -and (Get-Service $entry.Name).Status -eq 'Running') { Stop-Service -Name $entry.Name }
            }
        }
        'Animations' { Invoke-AnimationPreference -Write -Enabled $false }
        'Power' {
            $id = $script:State[$Tweak.Id].Original.Added
            if ((Invoke-WindowsUtility powercfg.exe @('/list') | Out-String) -notmatch [regex]::Escape($id)) {
                Invoke-WindowsUtility powercfg.exe @('/duplicatescheme', 'e9a42b02-d5df-448d-aa00-03f14749eb61', $id) | Out-Null
            }
            Invoke-WindowsUtility powercfg.exe @('/setactive', $id) | Out-Null
        }
    }
}

# Restores the values captured before this app first applied the selected tweak.
function Undo-Tweak($Tweak) {
    if (!$script:State.Contains($Tweak.Id)) { return }
    $original = $script:State[$Tweak.Id].Original
    switch ($Tweak.Kind) {
        'Registry' {
            if ($original.Exists) {
                New-ItemProperty -LiteralPath $Tweak.Path -Name $Tweak.Name -PropertyType $original.Type -Value $original.Value -Force | Out-Null
            } elseif (Test-Path -LiteralPath $Tweak.Path) {
                if ($Tweak.Name -in (Get-Item -LiteralPath $Tweak.Path).GetValueNames()) {
                    Remove-ItemProperty -LiteralPath $Tweak.Path -Name $Tweak.Name
                }
            }
        }
        'Services' {
            foreach ($entry in $original) {
                Set-Service -Name $entry.Name -StartupType $entry.Start
                if ($null -ne $entry.Delayed) {
                    Set-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$($entry.Name)" DelayedAutoStart ([int]$entry.Delayed)
                }
                if ($entry.Running) { Start-Service -Name $entry.Name }
            }
        }
        'Animations' { Invoke-AnimationPreference -Write -Enabled ([bool]$original) }
        'Power' {
            if ((Get-PowerScheme) -eq $original.Added) {
                Invoke-WindowsUtility powercfg.exe @('/setactive', $original.Previous) | Out-Null
            }
            if ((Invoke-WindowsUtility powercfg.exe @('/list') | Out-String) -match [regex]::Escape($original.Added)) {
                Invoke-WindowsUtility powercfg.exe @('/delete', $original.Added) | Out-Null
            }
        }
    }
    $script:State.Remove($Tweak.Id)
    Save-TweakState
}

# Checks that the graphics driver still matches the selection and is safe to target.
function Get-RemovableDriver($Selected) {
    $drivers = @(Get-CimInstance Win32_PnPSignedDriver)
    $current = $drivers | Where-Object DeviceID -EQ $Selected.DeviceID | Select-Object -First 1
    if (!$current -or $current.DeviceClass -ne 'DISPLAY' -or
        $current.DeviceID -notmatch '^PCI\\VEN_(10DE|1002)&' -or
        $current.InfName -ne $Selected.InfName -or $current.DriverVersion -ne $Selected.DriverVersion -or
        $current.InfName -notmatch '^oem[0-9]+\.inf$') {
        throw 'The selected driver is no longer eligible. Refresh the graphics adapter list.'
    }
    if (@($drivers | Where-Object InfName -EQ $current.InfName).Count -ne 1) {
        throw 'This driver package is shared by multiple devices.'
    }
    $current
}

# Backs up the verified OEM graphics package and requests its removal without forcing it.
function Remove-GraphicsDriver($Selected) {
    $driver = Get-RemovableDriver $Selected
    $backup = Join-Path $script:DataDir ('Drivers\' + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $backup -Force | Out-Null
    Invoke-WindowsUtility pnputil.exe @('/export-driver', $driver.InfName, $backup) | Out-Null
    if (!(Get-ChildItem -LiteralPath $backup -Filter '*.inf' -Recurse | Select-Object -First 1)) {
        throw 'Driver export did not produce an INF file.'
    }
    New-RecoveryPoint -AllowSessionCheckpoint
    $driver = Get-RemovableDriver $Selected
    Invoke-WindowsUtility pnputil.exe @('/delete-driver', $driver.InfName, '/uninstall') | Out-String
    "Backup: $backup"
}

# Checks the publisher of a downloaded vendor installer before running it.
function Start-GraphicsInstaller($Selected, [string]$Installer) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Installer
    $vendor = if ($Selected.DeviceID -match '^PCI\\VEN_10DE&') { 'NVIDIA Corporation' } else { 'Advanced Micro Devices' }
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch [regex]::Escape($vendor)) {
        throw "Select an installer with a valid $vendor digital signature."
    }
    New-RecoveryPoint -AllowSessionCheckpoint
    $process = Start-Process -FilePath $Installer -Wait -PassThru
    if ($process.ExitCode -notin @(0, 3010)) {
        throw "The installer returned exit code $($process.ExitCode)."
    }
    "Installer exited with code $($process.ExitCode). Confirm the driver version after any required restart."
}
