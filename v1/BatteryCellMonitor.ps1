<#
.SYNOPSIS
    Battery Cell Monitor (6S) - Logger, 2-Point EEPROM Calibration Wizard & Excel Grapher
.DESCRIPTION
    GUI tool for Arduino Nano (ATmega328P) 6-Cell Series Battery Monitor:
    - Logs PC-timestamped Cell 1..6 voltages and A1..A6 tap voltages to CSV
    - Auto-saves every row to disk and auto-reconnects if USB disconnects
    - Prevents Windows sleep during active overnight logging
    - 2-Point Linear Calibration Wizard (individual pin or all pins) with circular EEPROM storage
    - Generates an Excel (.xlsx) workbook with a clean Line Graph of Cell 1..6 over time
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# --- Windows API to Prevent System Sleep During Overnight Logging ---
$sleepApiCode = @'
using System;
using System.Runtime.InteropServices;
public static class PowerHelper {
    [DllImport("kernel32.dll", CharSet = CharSet.Auto, SetLastError = true)]
    public static extern uint SetThreadExecutionState(uint esFlags);
    public const uint ES_CONTINUOUS = 0x80000000;
    public const uint ES_SYSTEM_REQUIRED = 0x00000001;
}
'@
Add-Type -TypeDefinition $sleepApiCode -Language CSharp

function Set-PreventSleep([bool]$Prevent) {
    try {
        if ($Prevent) {
            [void][PowerHelper]::SetThreadExecutionState([PowerHelper]::ES_CONTINUOUS -bor [PowerHelper]::ES_SYSTEM_REQUIRED)
        } else {
            [void][PowerHelper]::SetThreadExecutionState([PowerHelper]::ES_CONTINUOUS)
        }
    } catch {}
}

# --- Global / Script State ---
$script:SerialPort = $null
$script:SerialReadBuffer = ""
$script:IsLogging = $false
$script:InWizard = $false
$script:WantConnection = $false
$script:TargetPortName = ""
$script:LastReconnectAttempt = [DateTime]::MinValue
$script:LastDataTime = [DateTime]::MinValue
$script:SampleCount = 0
$script:LogFilePath = Join-Path $PSScriptRoot ("battery_log_{0}.csv" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
$script:PendingCommandLines = New-Object System.Collections.Generic.Queue[string]
$script:CalInfo = @{
    Slot = -1
    Seq  = 0
    Mask = 0
    Slopes  = @(0.0032258, 0.0032258, 0.0032258, 0.0032258, 0.0032258, 0.0032258)
    Offsets = @(0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
}

# --- Helper: Discover COM Ports & Check Driver Status ---
function Get-SerialPortList {
    $ports = [System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object
    $descriptions = @{}
    try {
        $pnpList = Get-CimInstance -ClassName Win32_PnPEntity -Filter "Name LIKE '%(COM%'" -ErrorAction SilentlyContinue
        foreach ($item in $pnpList) {
            if ($item.Name -match '\((COM\d+)\)') {
                $descriptions[$matches[1]] = $item.Name
            }
        }
    } catch {}

    $result = @()
    foreach ($p in $ports) {
        if ($descriptions.ContainsKey($p)) {
            $result += [PSCustomObject]@{ Port = $p; Display = $descriptions[$p] }
        } else {
            $result += [PSCustomObject]@{ Port = $p; Display = $p }
        }
    }
    return $result
}

function Get-UsbHardwareProblem {
    try {
        $errDevices = @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction SilentlyContinue |
            Where-Object { $_.ConfigManagerErrorCode -ne 0 })
        foreach ($dev in $errDevices) {
            if ($dev.DeviceID -match 'VID_0000&PID_000' -or $dev.Name -match 'Descriptor Request Failed|Unknown USB Device') {
                return "USB_ERROR_43"
            }
            if ($dev.Name -match 'USB2\.0-Serial|FT232|CH340|CP210|USB Serial|Arduino' -or
                $dev.DeviceID -match 'VID_1A86|VID_0403|VID_2341|VID_10C4') {
                return "MISSING_DRIVER"
            }
        }
        return $null
    } catch {
        return $null
    }
}

# --- Serial Communication Helpers ---
function Connect-Arduino([string]$PortName) {
    Disconnect-Arduino
    try {
        $sp = New-Object System.IO.Ports.SerialPort($PortName, 115200, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
        $sp.ReadTimeout = 400
        $sp.WriteTimeout = 400
        $sp.DtrEnable = $true
        $sp.NewLine = "`n"
        $sp.Open()
        $script:SerialPort = $sp
        $script:SerialReadBuffer = ""
        $script:TargetPortName = $PortName
        $script:WantConnection = $true
        $script:LastDataTime = [DateTime]::Now
        return $true
    } catch {
        $script:SerialPort = $null
        return $false
    }
}

function Disconnect-Arduino {
    if ($null -ne $script:SerialPort) {
        try {
            if ($script:SerialPort.IsOpen) {
                $script:SerialPort.Close()
            }
        } catch {}
        try {
            $script:SerialPort.Dispose()
        } catch {}
        $script:SerialPort = $null
    }
}

function Set-LiveDisplayDisconnected {
    for ($i = 0; $i -lt 6; $i++) {
        $script:CellValueLabels[$i].Text = "DISCONNECTED"
        $script:CellValueLabels[$i].ForeColor = [System.Drawing.Color]::DarkOrange
        $script:TapValueLabels[$i].Text  = "Pin A$($i+1): ---.---- V"
    }
    $script:lblPackTotal.Text = "Pack Total (A6): DISCONNECTED"
    $script:lblHardwareWarning.Text = "Arduino is disconnected from $($script:TargetPortName). Plug it back in to auto-resume."
    $script:lblHardwareWarning.ForeColor = [System.Drawing.Color]::Firebrick
}

function Handle-UnexpectedDisconnect([string]$Reason = "") {
    Disconnect-Arduino
    Set-LiveDisplayDisconnected
    if ($script:IsLogging) {
        $script:lblStatus.Text = "DISCONNECTED from $($script:TargetPortName)! CSV is safe ($($script:SampleCount) rows saved). Waiting to auto-reconnect..."
        $script:lblStatus.ForeColor = [System.Drawing.Color]::Firebrick
    } else {
        $script:lblStatus.Text = "DISCONNECTED from $($script:TargetPortName)! Waiting to auto-reconnect when plugged back in..."
        $script:lblStatus.ForeColor = [System.Drawing.Color]::DarkOrange
    }
}

function Send-ArduinoCommand([string]$Cmd, [string]$ExpectedPrefix = "", [int]$TimeoutMs = 3000) {
    if ($null -eq $script:SerialPort -or -not $script:SerialPort.IsOpen) {
        return $null
    }
    try {
        while ($script:PendingCommandLines.Count -gt 0) {
            [void]$script:PendingCommandLines.Dequeue()
        }
        $script:SerialPort.WriteLine($Cmd)
        if ([string]::IsNullOrEmpty($ExpectedPrefix)) {
            return "SENT"
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
            Read-SerialIncoming
            if ($null -eq $script:SerialPort) {
                return $null
            }
            while ($script:PendingCommandLines.Count -gt 0) {
                $line = $script:PendingCommandLines.Dequeue()
                if ($line.StartsWith($ExpectedPrefix) -or $line.StartsWith("#CAL_ERR") -or $line.StartsWith("#ERR")) {
                    return $line
                }
            }
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 25
        }
        return $null
    } catch {
        Handle-UnexpectedDisconnect $_.Exception.Message
        return $null
    }
}

function Parse-CalInfoLine([string]$Line) {
    # Format: #CAL_INFO,slot=0,seq=1,mask=63,m1,b1,m2,b2,m3,b3,m4,b4,m5,b5,m6,b6
    $parts = $Line.Split(',')
    if ($parts.Count -lt 16) { return }
    foreach ($p in $parts[1..3]) {
        $kv = $p.Split('=')
        if ($kv.Count -eq 2) {
            switch ($kv[0]) {
                "slot" { $script:CalInfo.Slot = [int]$kv[1] }
                "seq"  { $script:CalInfo.Seq  = [uint32]$kv[1] }
                "mask" { $script:CalInfo.Mask = [int]$kv[1] }
            }
        }
    }
    for ($i = 0; $i -lt 6; $i++) {
        $mIdx = 4 + ($i * 2)
        $bIdx = 5 + ($i * 2)
        $mVal = 0.0
        $bVal = 0.0
        if ([double]::TryParse($parts[$mIdx], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$mVal)) {
            $script:CalInfo.Slopes[$i] = $mVal
        }
        if ([double]::TryParse($parts[$bIdx], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$bVal)) {
            $script:CalInfo.Offsets[$i] = $bVal
        }
    }
    Update-EepromBanner
}

function Append-CsvRow([string]$CsvLine) {
    $parts = $CsvLine.Split(',')
    if ($parts.Count -ne 12) { return }

    # Validate all 12 values are valid numbers
    $vals = New-Object double[] 12
    for ($i = 0; $i -lt 12; $i++) {
        $parsed = 0.0
        if (-not [double]::TryParse($parts[$i].Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
            return
        }
        $vals[$i] = $parsed
    }

    $script:LastDataTime = [DateTime]::Now
    $timestamp = $script:LastDataTime.ToString("yyyy-MM-dd HH:mm:ss.fff")

    # Update Live GUI Readouts
    $allSaturated = $true
    $allZero = $true
    for ($i = 0; $i -lt 6; $i++) {
        $cellV = $vals[$i]
        $tapV  = $vals[$i + 6]
        $script:CellValueLabels[$i].Text = ("{0:F4} V" -f $cellV)
        $script:CellValueLabels[$i].ForeColor = [System.Drawing.Color]::DarkGreen
        $script:TapValueLabels[$i].Text  = ("Pin A$($i+1) Abs: {0:F4} V" -f $tapV)

        # Check if raw ADC is saturated at full scale (1023)
        $expectedMax = ($script:CalInfo.Slopes[$i] * 1022.5) + $script:CalInfo.Offsets[$i]
        if ($tapV -lt $expectedMax) { $allSaturated = $false }
        if ([Math]::Abs($tapV) -gt 0.005) { $allZero = $false }
    }
    $script:lblPackTotal.Text = ("Pack Total (A6): {0:F4} V" -f $vals[11])

    # Hardware diagnostic hint for AREF / identical pin voltages
    if ($allSaturated) {
        $script:lblHardwareWarning.Text = "NOTICE: Pins A1-A6 are all at max scale (3.3000V / ADC=1023), so Cell 2-6 differences (A2-A1, etc.) equal 0.0000V. Ensure 3V3 is wired to AREF!"
        $script:lblHardwareWarning.ForeColor = [System.Drawing.Color]::Firebrick
    } elseif ($allZero) {
        $script:lblHardwareWarning.Text = "All pins A1-A6 are currently at 0.0000V."
        $script:lblHardwareWarning.ForeColor = [System.Drawing.Color]::DimGray
    } else {
        $script:lblHardwareWarning.Text = "Live stream active (Last sample: $timestamp)"
        $script:lblHardwareWarning.ForeColor = [System.Drawing.Color]::ForestGreen
    }

    # If actively logging, write immediately to disk and flush
    if ($script:IsLogging) {
        try {
            $dir = Split-Path -Parent $script:LogFilePath
            if (-not [string]::IsNullOrEmpty($dir) -and -not (Test-Path $dir)) {
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
            }
            if (-not (Test-Path $script:LogFilePath) -or (Get-Item $script:LogFilePath).Length -eq 0) {
                $header = "Timestamp,Cell1_V,Cell2_V,Cell3_V,Cell4_V,Cell5_V,Cell6_V,A1_V,A2_V,A3_V,A4_V,A5_V,A6_V`r`n"
                [System.IO.File]::AppendAllText($script:LogFilePath, $header, [System.Text.Encoding]::UTF8)
            }
            $formattedNums = ($vals | ForEach-Object { $_.ToString("F4", [System.Globalization.CultureInfo]::InvariantCulture) }) -join ","
            $rowText = "$timestamp,$formattedNums`r`n"
            [System.IO.File]::AppendAllText($script:LogFilePath, $rowText, [System.Text.Encoding]::UTF8)

            $script:SampleCount++
            $script:lblSampleCount.Text = "Samples Logged: $($script:SampleCount)"
            $script:lblLastSaved.Text = "Last Auto-Save: $timestamp"
        } catch {
            $script:lblStatus.Text = "Disk Write Error: $($_.Exception.Message)"
            $script:lblStatus.ForeColor = [System.Drawing.Color]::Firebrick
        }
    }
}

function Process-SerialLine([string]$Line) {
    $Line = $Line.Trim()
    if ([string]::IsNullOrEmpty($Line)) { return }

    # Strip any bootloader garbage bytes preceding '#'
    $hashIdx = $Line.IndexOf('#')
    if ($hashIdx -ge 0) {
        $Line = $Line.Substring($hashIdx)
        $script:LastDataTime = [DateTime]::Now
        if ($Line.StartsWith("#CAL_INFO,")) {
            Parse-CalInfoLine $Line
        } elseif ($Line.StartsWith("#READY,")) {
            try {
                $script:SerialPort.WriteLine("GETCAL")
                $ms = [int]($script:numInterval.Value * 1000)
                if ($ms -ne 1000) {
                    $script:SerialPort.WriteLine("INTERVAL $ms")
                }
            } catch {}
        }
        $script:PendingCommandLines.Enqueue($Line)
    } else {
        Append-CsvRow $Line
    }
}

function Read-SerialIncoming {
    if ($null -eq $script:SerialPort) { return }
    try {
        if (-not $script:SerialPort.IsOpen) {
            throw (New-Object System.IO.IOException("Serial port closed"))
        }
        $available = $script:SerialPort.BytesToRead
        if ($available -gt 0) {
            $chunk = $script:SerialPort.ReadExisting()
            $script:SerialReadBuffer += $chunk
            while ($script:SerialReadBuffer.Contains("`n")) {
                $idx = $script:SerialReadBuffer.IndexOf("`n")
                $line = $script:SerialReadBuffer.Substring(0, $idx).Trim("`r")
                $script:SerialReadBuffer = $script:SerialReadBuffer.Substring($idx + 1)
                Process-SerialLine $line
            }
        }
    } catch {
        Handle-UnexpectedDisconnect $_.Exception.Message
    }
}

# --- Excel Chart Generator (Uses Installed Microsoft Excel COM) ---
function New-ExcelBatteryChart([string]$CsvPath) {
    if (-not (Test-Path $CsvPath)) {
        [System.Windows.Forms.MessageBox]::Show("CSV file not found:`n$CsvPath", "File Not Found", "OK", "Warning") | Out-Null
        return
    }

    $rows = @(Import-Csv -Path $CsvPath)
    if ($null -eq $rows -or $rows.Count -lt 2) {
        [System.Windows.Forms.MessageBox]::Show("The selected CSV file has fewer than 2 data rows. Log some data first before generating a graph.", "Not Enough Data", "OK", "Information") | Out-Null
        return
    }

    $rowCount = $rows.Count
    $colNames = @("Timestamp", "Cell1_V", "Cell2_V", "Cell3_V", "Cell4_V", "Cell5_V", "Cell6_V", "A1_V", "A2_V", "A3_V", "A4_V", "A5_V", "A6_V")
    $colCount = $colNames.Count

    $script:lblStatus.Text = "Generating Excel workbook and line chart ($rowCount rows)..."
    $script:lblStatus.ForeColor = [System.Drawing.Color]::RoyalBlue
    [System.Windows.Forms.Application]::DoEvents()

    $excel = $null
    $workbook = $null
    $sheet = $null

    try {
        $excel = New-Object -ComObject Excel.Application
        $excel.Visible = $false
        $excel.DisplayAlerts = $false

        $workbook = $excel.Workbooks.Add()
        $sheet = $workbook.Worksheets.Item(1)
        $sheet.Name = "Battery Data"

        # Build 2D object array for fast bulk transfer into Excel
        $totalRows = $rowCount + 1
        $matrix = New-Object 'object[,]' $totalRows, $colCount
        for ($c = 0; $c -lt $colCount; $c++) {
            $matrix[0, $c] = $colNames[$c]
        }

        for ($r = 0; $r -lt $rowCount; $r++) {
            $item = $rows[$r]
            $rowIdx = $r + 1
            $matrix[$rowIdx, 0] = [string]$item.Timestamp
            for ($c = 1; $c -lt $colCount; $c++) {
                $propName = $colNames[$c]
                $val = 0.0
                if ([double]::TryParse([string]$item.$propName, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$val)) {
                    $matrix[$rowIdx, $c] = $val
                } else {
                    $matrix[$rowIdx, $c] = 0.0
                }
            }
        }

        $startCell = $sheet.Cells.Item(1, 1)
        $endCell   = $sheet.Cells.Item($rowCount + 1, $colCount)
        $range     = $sheet.Range($startCell, $endCell)
        $range.Value2 = $matrix

        # Format Header Row & Numbers
        $headerRange = $sheet.Range($sheet.Cells.Item(1, 1), $sheet.Cells.Item(1, $colCount))
        $headerRange.Font.Bold = $true
        $headerRange.Interior.ColorIndex = 15

        $numRange = $sheet.Range($sheet.Cells.Item(2, 2), $sheet.Cells.Item($rowCount + 1, $colCount))
        $numRange.NumberFormat = "0.0000"
        $sheet.Columns.AutoFit() | Out-Null

        # Create Embedded Line Chart for Individual Cell Voltages (Columns A..G = Timestamp + Cell1_V..Cell6_V)
        $chartObjects = $sheet.ChartObjects()
        $chartObj = $chartObjects.Add(450, 20, 780, 440)
        $chart = $chartObj.Chart

        $chartSourceRange = $sheet.Range($sheet.Cells.Item(1, 1), $sheet.Cells.Item($rowCount + 1, 7))
        $chart.SetSourceData($chartSourceRange, 2) # 2 = xlColumns
        $chart.ChartType = 4 # 4 = xlLine (Simple clean line graph)

        $chart.HasTitle = $true
        $chart.ChartTitle.Text = "Battery Cell Voltages Over Time (Cells 1 - 6)"
        $chart.HasLegend = $true
        $chart.Legend.Position = -4152 # xlLegendPositionRight

        $xAxis = $chart.Axes(1) # xlCategory
        $xAxis.HasTitle = $true
        $xAxis.AxisTitle.Text = "Timestamp"

        $yAxis = $chart.Axes(2) # xlValue
        $yAxis.HasTitle = $true
        $yAxis.AxisTitle.Text = "Cell Voltage (V)"

        $xlsxPath = [System.IO.Path]::ChangeExtension($CsvPath, ".xlsx")
        if (Test-Path $xlsxPath) {
            try { Remove-Item $xlsxPath -Force -ErrorAction Stop } catch {
                $xlsxPath = Join-Path (Split-Path -Parent $CsvPath) ("{0}_{1}.xlsx" -f [System.IO.Path]::GetFileNameWithoutExtension($CsvPath), (Get-Date -Format "HHmmss"))
            }
        }

        $workbook.SaveAs($xlsxPath, 51) # 51 = xlOpenXMLWorkbook (.xlsx)
        $excel.Visible = $true

        $script:lblStatus.Text = "Saved & opened Excel graph: $(Split-Path -Leaf $xlsxPath)"
        $script:lblStatus.ForeColor = [System.Drawing.Color]::ForestGreen
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Failed to generate Excel graph:`n$($_.Exception.Message)", "Excel Error", "OK", "Error") | Out-Null
        $script:lblStatus.Text = "Excel graph error."
        $script:lblStatus.ForeColor = [System.Drawing.Color]::Firebrick
        if ($null -ne $excel -and -not $excel.Visible) {
            try { $excel.Quit() } catch {}
        }
    } finally {
        if ($null -ne $sheet)    { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($sheet) }
        if ($null -ne $workbook) { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($workbook) }
        if ($null -ne $excel)    { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($excel) }
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
    }
}

# --- Calibration Wizard Modal Dialog ---
function Show-CalibrationWizard {
    if ($null -eq $script:SerialPort -or -not $script:SerialPort.IsOpen) {
        if ($script:cmbPorts.SelectedIndex -ge 0) {
            $selPort = $script:PortItems[$script:cmbPorts.SelectedIndex].Port
            if (-not (Connect-Arduino $selPort)) {
                [System.Windows.Forms.MessageBox]::Show("Could not open $selPort. Check your Arduino USB connection.", "Connection Error", "OK", "Warning") | Out-Null
                return
            }
            $script:btnConnect.Text = "Disconnect"
            Start-Sleep -Milliseconds 1600 # Wait for Nano boot after DTR reset
            Read-SerialIncoming
        } else {
            [System.Windows.Forms.MessageBox]::Show("Please select and connect to your Arduino Nano COM port first.", "Not Connected", "OK", "Information") | Out-Null
            return
        }
    }

    $script:InWizard = $true

    # Pause continuous CSV output while calibrating
    [void](Send-ArduinoCommand "PAUSE" "#OK" 1500)
    $calResp = Send-ArduinoCommand "GETCAL" "#CAL_INFO" 1500
    if ($null -ne $calResp) { Parse-CalInfoLine $calResp }

    $wiz = New-Object System.Windows.Forms.Form
    $wiz.Text = "2-Point Linear Calibration Wizard (Circular EEPROM)"
    $wiz.Size = New-Object System.Drawing.Size(680, 560)
    $wiz.StartPosition = "CenterParent"
    $wiz.FormBorderStyle = "FixedDialog"
    $wiz.MaximizeBox = $false
    $wiz.MinimizeBox = $false
    $wiz.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

    $lblWizInfo = New-Object System.Windows.Forms.Label
    $lblWizInfo.Location = New-Object System.Drawing.Point(16, 12)
    $lblWizInfo.Size = New-Object System.Drawing.Size(635, 42)
    $lblWizInfo.Text = "Connect a known voltage source to the selected battery tap(s) or pin(s). Point 1 and Point 2 compute a linear equation (V = m*ADC + b) and store it into the next slot of the 16-slot circular EEPROM."
    $wiz.Controls.Add($lblWizInfo)

    $lblSlotBanner = New-Object System.Windows.Forms.Label
    $lblSlotBanner.Location = New-Object System.Drawing.Point(16, 58)
    $lblSlotBanner.Size = New-Object System.Drawing.Size(635, 22)
    $lblSlotBanner.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
    $lblSlotBanner.ForeColor = [System.Drawing.Color]::DarkSlateBlue
    $wiz.Controls.Add($lblSlotBanner)

    # Current Calibration Table (ListView)
    $lvCal = New-Object System.Windows.Forms.ListView
    $lvCal.Location = New-Object System.Drawing.Point(16, 84)
    $lvCal.Size = New-Object System.Drawing.Size(635, 175)
    $lvCal.View = [System.Windows.Forms.View]::Details
    $lvCal.FullRowSelect = $true
    $lvCal.GridLines = $true
    [void]$lvCal.Columns.Add("Pin / Tap", 95)
    [void]$lvCal.Columns.Add("Status", 120)
    [void]$lvCal.Columns.Add("Slope (m)", 110)
    [void]$lvCal.Columns.Add("Offset (b)", 100)
    [void]$lvCal.Columns.Add("Live ADC", 95)
    [void]$lvCal.Columns.Add("Live Volts", 100)

    for ($i = 0; $i -lt 6; $i++) {
        $li = New-Object System.Windows.Forms.ListViewItem("A$($i+1) (Tap $($i+1))")
        [void]$li.SubItems.Add("Default (0-3.3V)")
        [void]$li.SubItems.Add("0.0032258")
        [void]$li.SubItems.Add("0.00000")
        [void]$li.SubItems.Add("---")
        [void]$li.SubItems.Add("---")
        [void]$lvCal.Items.Add($li)
    }
    $wiz.Controls.Add($lvCal)

    function Refresh-WizardTable {
        if ($null -eq $script:SerialPort -or -not $script:SerialPort.IsOpen -or ([System.IO.Ports.SerialPort]::GetPortNames() -notcontains $script:TargetPortName)) {
            $lblSlotBanner.Text = "DISCONNECTED from $($script:TargetPortName)!"
            $lblSlotBanner.ForeColor = [System.Drawing.Color]::Firebrick
            return
        }
        $slotTxt = if ($script:CalInfo.Slot -ge 0) { "Slot $($script:CalInfo.Slot) of 15" } else { "None (Factory Default 0-3.3V)" }
        $lblSlotBanner.Text = "Circular EEPROM Status: $slotTxt   |   Total EEPROM Writes (Seq): $($script:CalInfo.Seq)"
        $lblSlotBanner.ForeColor = [System.Drawing.Color]::DarkSlateBlue

        $rawResp = Send-ArduinoCommand "READRAW" "#RAW" 1000
        $rawParts = if ($null -ne $rawResp) { $rawResp.Split(',') } else { @() }

        for ($i = 0; $i -lt 6; $i++) {
            $isCal = ($script:CalInfo.Mask -band (1 -shl $i)) -ne 0
            $lvCal.Items[$i].SubItems[1].Text = if ($isCal) { "Calibrated" } else { "Default (0-3.3V)" }
            $lvCal.Items[$i].SubItems[2].Text = ("{0:F7}" -f $script:CalInfo.Slopes[$i])
            $lvCal.Items[$i].SubItems[3].Text = ("{0:F5}" -f $script:CalInfo.Offsets[$i])
            if ($rawParts.Count -ge 13) {
                $lvCal.Items[$i].SubItems[4].Text = $rawParts[1 + $i]
                $lvCal.Items[$i].SubItems[5].Text = "$($rawParts[7 + $i]) V"
            }
        }
    }

    # Target Selector
    $grpSteps = New-Object System.Windows.Forms.GroupBox
    $grpSteps.Text = "Calibration Steps"
    $grpSteps.Location = New-Object System.Drawing.Point(16, 268)
    $grpSteps.Size = New-Object System.Drawing.Size(635, 195)
    $wiz.Controls.Add($grpSteps)

    $lblTarget = New-Object System.Windows.Forms.Label
    $lblTarget.Text = "Target Pin(s):"
    $lblTarget.Location = New-Object System.Drawing.Point(16, 28)
    $lblTarget.Size = New-Object System.Drawing.Size(95, 24)
    $grpSteps.Controls.Add($lblTarget)

    $cmbTarget = New-Object System.Windows.Forms.ComboBox
    $cmbTarget.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $cmbTarget.Location = New-Object System.Drawing.Point(115, 25)
    $cmbTarget.Size = New-Object System.Drawing.Size(260, 26)
    $targetOptions = @(
        @{ Name = "All Pins at Once (A1 - A6)"; Mask = 63 },
        @{ Name = "A1 Only (Tap 1 / Cell 1)";   Mask = 1  },
        @{ Name = "A2 Only (Tap 2)";            Mask = 2  },
        @{ Name = "A3 Only (Tap 3)";            Mask = 4  },
        @{ Name = "A4 Only (Tap 4)";            Mask = 8  },
        @{ Name = "A5 Only (Tap 5)";            Mask = 16 },
        @{ Name = "A6 Only (Tap 6)";            Mask = 32 }
    )
    foreach ($opt in $targetOptions) { [void]$cmbTarget.Items.Add($opt.Name) }
    $cmbTarget.SelectedIndex = 0
    $grpSteps.Controls.Add($cmbTarget)

    $btnRefreshRaw = New-Object System.Windows.Forms.Button
    $btnRefreshRaw.Text = "Refresh Live Readings"
    $btnRefreshRaw.Location = New-Object System.Drawing.Point(390, 23)
    $btnRefreshRaw.Size = New-Object System.Drawing.Size(155, 28)
    $btnRefreshRaw.Add_Click({ Refresh-WizardTable })
    $grpSteps.Controls.Add($btnRefreshRaw)

    # Point 1 Row
    $lblPt1 = New-Object System.Windows.Forms.Label
    $lblPt1.Text = "Point 1 Known Voltage (V):"
    $lblPt1.Location = New-Object System.Drawing.Point(16, 72)
    $lblPt1.Size = New-Object System.Drawing.Size(175, 24)
    $grpSteps.Controls.Add($lblPt1)

    $txtV1 = New-Object System.Windows.Forms.TextBox
    $txtV1.Text = "0.500"
    $txtV1.Location = New-Object System.Drawing.Point(195, 69)
    $txtV1.Size = New-Object System.Drawing.Size(90, 26)
    $grpSteps.Controls.Add($txtV1)

    $btnCal1 = New-Object System.Windows.Forms.Button
    $btnCal1.Text = "1. Capture Point 1"
    $btnCal1.Location = New-Object System.Drawing.Point(300, 67)
    $btnCal1.Size = New-Object System.Drawing.Size(175, 30)
    $btnCal1.BackColor = [System.Drawing.Color]::AliceBlue
    $grpSteps.Controls.Add($btnCal1)

    # Point 2 Row
    $lblPt2 = New-Object System.Windows.Forms.Label
    $lblPt2.Text = "Point 2 Known Voltage (V):"
    $lblPt2.Location = New-Object System.Drawing.Point(16, 114)
    $lblPt2.Size = New-Object System.Drawing.Size(175, 24)
    $grpSteps.Controls.Add($lblPt2)

    $txtV2 = New-Object System.Windows.Forms.TextBox
    $txtV2.Text = "3.000"
    $txtV2.Location = New-Object System.Drawing.Point(195, 111)
    $txtV2.Size = New-Object System.Drawing.Size(90, 26)
    $grpSteps.Controls.Add($txtV2)

    $btnCal2 = New-Object System.Windows.Forms.Button
    $btnCal2.Text = "2. Capture Point 2 && Save EEPROM"
    $btnCal2.Location = New-Object System.Drawing.Point(300, 109)
    $btnCal2.Size = New-Object System.Drawing.Size(245, 30)
    $btnCal2.BackColor = [System.Drawing.Color]::Honeydew
    $btnCal2.Enabled = $false
    $grpSteps.Controls.Add($btnCal2)

    $lblWizStatus = New-Object System.Windows.Forms.Label
    $lblWizStatus.Location = New-Object System.Drawing.Point(16, 152)
    $lblWizStatus.Size = New-Object System.Drawing.Size(600, 32)
    $lblWizStatus.Text = "Step 1: Apply your first known voltage to the selected pin(s), enter the voltage above, and click '1. Capture Point 1'."
    $lblWizStatus.ForeColor = [System.Drawing.Color]::DimGray
    $grpSteps.Controls.Add($lblWizStatus)

    $cmbTarget.Add_SelectedIndexChanged({
        $btnCal2.Enabled = $false
        $lblWizStatus.Text = "Target changed. Please capture Point 1 first."
        $lblWizStatus.ForeColor = [System.Drawing.Color]::DimGray
    })

    $btnCal1.Add_Click({
        $v1 = 0.0
        if (-not [double]::TryParse($txtV1.Text.Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v1)) {
            [System.Windows.Forms.MessageBox]::Show("Please enter a valid number for Point 1 Voltage (e.g. 0.500).", "Invalid Input", "OK", "Warning") | Out-Null
            return
        }
        $mask = $targetOptions[$cmbTarget.SelectedIndex].Mask
        $cmd = ("CAL1 {0} {1}" -f $mask, $v1.ToString("F4", [System.Globalization.CultureInfo]::InvariantCulture))
        $resp = Send-ArduinoCommand $cmd "#CAL1_OK" 2500
        if ($null -ne $resp -and $resp.StartsWith("#CAL1_OK")) {
            $btnCal2.Enabled = $true
            $lblWizStatus.Text = "Point 1 captured at $v1 V! Now apply your second known voltage, enter Point 2 Voltage, and click Step 2."
            $lblWizStatus.ForeColor = [System.Drawing.Color]::DarkGreen
            Refresh-WizardTable
        } else {
            $lblWizStatus.Text = "Failed to capture Point 1 ($resp)."
            $lblWizStatus.ForeColor = [System.Drawing.Color]::Firebrick
        }
    })

    $btnCal2.Add_Click({
        $v2 = 0.0
        if (-not [double]::TryParse($txtV2.Text.Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v2)) {
            [System.Windows.Forms.MessageBox]::Show("Please enter a valid number for Point 2 Voltage (e.g. 3.000).", "Invalid Input", "OK", "Warning") | Out-Null
            return
        }
        $mask = $targetOptions[$cmbTarget.SelectedIndex].Mask
        $cmd = ("CAL2 {0} {1}" -f $mask, $v2.ToString("F4", [System.Globalization.CultureInfo]::InvariantCulture))
        $resp = Send-ArduinoCommand $cmd "#CAL2_OK" 2500
        if ($null -ne $resp -and $resp.StartsWith("#CAL2_OK")) {
            $btnCal2.Enabled = $false
            $info = Send-ArduinoCommand "GETCAL" "#CAL_INFO" 1500
            if ($null -ne $info) { Parse-CalInfoLine $info }
            Refresh-WizardTable
            $lblWizStatus.Text = "Calibration saved to Circular EEPROM Slot $($script:CalInfo.Slot) (Seq $($script:CalInfo.Seq))!"
            $lblWizStatus.ForeColor = [System.Drawing.Color]::ForestGreen
        } else {
            $lblWizStatus.Text = "Calibration error: $resp (Make sure Point 2 ADC count differs from Point 1 and 3V3 is wired to AREF)."
            $lblWizStatus.ForeColor = [System.Drawing.Color]::Firebrick
        }
    })

    $btnResetCal = New-Object System.Windows.Forms.Button
    $btnResetCal.Text = "Reset Selected to Default (0 - 3.3V)"
    $btnResetCal.Location = New-Object System.Drawing.Point(16, 475)
    $btnResetCal.Size = New-Object System.Drawing.Size(250, 32)
    $btnResetCal.Add_Click({
        $mask = $targetOptions[$cmbTarget.SelectedIndex].Mask
        $targetName = $targetOptions[$cmbTarget.SelectedIndex].Name
        $confirm = [System.Windows.Forms.MessageBox]::Show("Reset $targetName back to uncalibrated 0 - 3.3V default in EEPROM?", "Confirm Reset", "YesNo", "Question")
        if ($confirm -eq "Yes") {
            $resp = Send-ArduinoCommand "RESETCAL $mask" "#RESET_OK" 2500
            $info = Send-ArduinoCommand "GETCAL" "#CAL_INFO" 1500
            if ($null -ne $info) { Parse-CalInfoLine $info }
            Refresh-WizardTable
            $lblWizStatus.Text = "Reset $targetName to 0-3.3V default (Slot $($script:CalInfo.Slot), Seq $($script:CalInfo.Seq))."
            $lblWizStatus.ForeColor = [System.Drawing.Color]::DarkSlateBlue
        }
    })
    $wiz.Controls.Add($btnResetCal)

    $btnCloseWiz = New-Object System.Windows.Forms.Button
    $btnCloseWiz.Text = "Done / Close"
    $btnCloseWiz.Location = New-Object System.Drawing.Point(530, 475)
    $btnCloseWiz.Size = New-Object System.Drawing.Size(120, 32)
    $btnCloseWiz.Add_Click({ $wiz.Close() })
    $wiz.Controls.Add($btnCloseWiz)

    $wizTimer = New-Object System.Windows.Forms.Timer
    $wizTimer.Interval = 900
    $wizTimer.Add_Tick({ Refresh-WizardTable })

    $wiz.Add_Shown({
        Refresh-WizardTable
        $wizTimer.Start()
    })
    $wiz.Add_FormClosing({
        $wizTimer.Stop()
        $wizTimer.Dispose()
        $script:InWizard = $false
        if ($null -ne $script:SerialPort -and $script:SerialPort.IsOpen) {
            [void](Send-ArduinoCommand "RESUME" "#OK" 1000)
        }
    })

    [void]$wiz.ShowDialog($script:form)
}

# ==============================================================================
# MAIN GUI WINDOW
# ==============================================================================
$script:form = New-Object System.Windows.Forms.Form
$script:form.Text = "Arduino Nano 6S Battery Cell Monitor & Logger"
$script:form.Size = New-Object System.Drawing.Size(760, 650)
$script:form.StartPosition = "CenterScreen"
$script:form.FormBorderStyle = "FixedSingle"
$script:form.MaximizeBox = $false
$script:form.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

# --- Group 1: Serial Connection & Driver Info ---
$grpConn = New-Object System.Windows.Forms.GroupBox
$grpConn.Text = "1. Arduino Nano Connection (115200 Baud | 3V3 wired to AREF)"
$grpConn.Location = New-Object System.Drawing.Point(14, 10)
$grpConn.Size = New-Object System.Drawing.Size(716, 108)
$script:form.Controls.Add($grpConn)

$lblPort = New-Object System.Windows.Forms.Label
$lblPort.Text = "COM Port:"
$lblPort.Location = New-Object System.Drawing.Point(14, 28)
$lblPort.Size = New-Object System.Drawing.Size(70, 24)
$grpConn.Controls.Add($lblPort)

$script:cmbPorts = New-Object System.Windows.Forms.ComboBox
$script:cmbPorts.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$script:cmbPorts.Location = New-Object System.Drawing.Point(88, 25)
$script:cmbPorts.Size = New-Object System.Drawing.Size(270, 26)
$grpConn.Controls.Add($script:cmbPorts)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = "Refresh"
$btnRefresh.Location = New-Object System.Drawing.Point(366, 24)
$btnRefresh.Size = New-Object System.Drawing.Size(80, 28)
$grpConn.Controls.Add($btnRefresh)

$script:btnConnect = New-Object System.Windows.Forms.Button
$script:btnConnect.Text = "Connect"
$script:btnConnect.Location = New-Object System.Drawing.Point(454, 24)
$script:btnConnect.Size = New-Object System.Drawing.Size(105, 28)
$script:btnConnect.BackColor = [System.Drawing.Color]::AliceBlue
$grpConn.Controls.Add($script:btnConnect)

$btnCalWizard = New-Object System.Windows.Forms.Button
$btnCalWizard.Text = "Calibration Wizard..."
$btnCalWizard.Location = New-Object System.Drawing.Point(567, 24)
$btnCalWizard.Size = New-Object System.Drawing.Size(135, 28)
$grpConn.Controls.Add($btnCalWizard)

$script:lblDriverNote = New-Object System.Windows.Forms.Label
$script:lblDriverNote.Location = New-Object System.Drawing.Point(14, 60)
$script:lblDriverNote.Size = New-Object System.Drawing.Size(688, 40)
$script:lblDriverNote.ForeColor = [System.Drawing.Color]::DimGray
$script:lblDriverNote.Text = "Driver Note: Windows 10/11 automatically installs the Arduino Nano USB driver (FTDI / CH340) via Windows Update when connected to the internet. If your Nano does not appear above, check Windows Update -> Optional Updates."
$grpConn.Controls.Add($script:lblDriverNote)

# --- Group 2: Live Battery Cell & Tap Voltages ---
$grpLive = New-Object System.Windows.Forms.GroupBox
$grpLive.Text = "2. Live Battery Readings (64x Oversampled | Cell Voltage = Diff, Pin A1..A6 = Absolute)"
$grpLive.Location = New-Object System.Drawing.Point(14, 124)
$grpLive.Size = New-Object System.Drawing.Size(716, 224)
$script:form.Controls.Add($grpLive)

$script:CellValueLabels = @()
$script:TapValueLabels  = @()

for ($i = 0; $i -lt 6; $i++) {
    $col = $i % 3
    $row = [Math]::Floor($i / 3)
    $xBase = 18 + ($col * 232)
    $yBase = 26 + ($row * 66)

    $pnl = New-Object System.Windows.Forms.Panel
    $pnl.Location = New-Object System.Drawing.Point($xBase, $yBase)
    $pnl.Size = New-Object System.Drawing.Size(218, 58)
    $pnl.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $pnl.BackColor = [System.Drawing.Color]::WhiteSmoke
    $grpLive.Controls.Add($pnl)

    $subFormula = if ($i -eq 0) { "= A1" } else { "= A$($i+1)-A$i" }
    $lblCellTitle = New-Object System.Windows.Forms.Label
    $lblCellTitle.Text = "Cell $($i+1) ($subFormula)"
    $lblCellTitle.Font = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
    $lblCellTitle.Location = New-Object System.Drawing.Point(6, 5)
    $lblCellTitle.Size = New-Object System.Drawing.Size(92, 20)
    $pnl.Controls.Add($lblCellTitle)

    $lblCellVal = New-Object System.Windows.Forms.Label
    $lblCellVal.Text = "---.---- V"
    $lblCellVal.Font = New-Object System.Drawing.Font("Consolas", 11.5, [System.Drawing.FontStyle]::Bold)
    $lblCellVal.ForeColor = [System.Drawing.Color]::DarkGreen
    $lblCellVal.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $lblCellVal.Location = New-Object System.Drawing.Point(96, 4)
    $lblCellVal.Size = New-Object System.Drawing.Size(114, 22)
    $pnl.Controls.Add($lblCellVal)
    $script:CellValueLabels += $lblCellVal

    $lblTapVal = New-Object System.Windows.Forms.Label
    $lblTapVal.Text = "Pin A$($i+1) Abs: ---.---- V"
    $lblTapVal.Font = New-Object System.Drawing.Font("Consolas", 9.5, [System.Drawing.FontStyle]::Regular)
    $lblTapVal.ForeColor = [System.Drawing.Color]::RoyalBlue
    $lblTapVal.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $lblTapVal.Location = New-Object System.Drawing.Point(6, 32)
    $lblTapVal.Size = New-Object System.Drawing.Size(204, 20)
    $pnl.Controls.Add($lblTapVal)
    $script:TapValueLabels += $lblTapVal
}

$script:lblPackTotal = New-Object System.Windows.Forms.Label
$script:lblPackTotal.Text = "Pack Total (A6): ---.---- V"
$script:lblPackTotal.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
$script:lblPackTotal.Location = New-Object System.Drawing.Point(18, 162)
$script:lblPackTotal.Size = New-Object System.Drawing.Size(240, 22)
$grpLive.Controls.Add($script:lblPackTotal)

$script:lblEepromSummary = New-Object System.Windows.Forms.Label
$script:lblEepromSummary.Text = "EEPROM Calibration: Waiting for Arduino..."
$script:lblEepromSummary.ForeColor = [System.Drawing.Color]::DarkSlateBlue
$script:lblEepromSummary.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$script:lblEepromSummary.Location = New-Object System.Drawing.Point(265, 162)
$script:lblEepromSummary.Size = New-Object System.Drawing.Size(433, 22)
$grpLive.Controls.Add($script:lblEepromSummary)

$script:lblHardwareWarning = New-Object System.Windows.Forms.Label
$script:lblHardwareWarning.Text = "Connect to Arduino to view live voltages."
$script:lblHardwareWarning.Font = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
$script:lblHardwareWarning.ForeColor = [System.Drawing.Color]::DimGray
$script:lblHardwareWarning.Location = New-Object System.Drawing.Point(18, 188)
$script:lblHardwareWarning.Size = New-Object System.Drawing.Size(680, 30)
$grpLive.Controls.Add($script:lblHardwareWarning)

function Update-EepromBanner {
    $calCount = 0
    for ($i = 0; $i -lt 6; $i++) {
        if (($script:CalInfo.Mask -band (1 -shl $i)) -ne 0) { $calCount++ }
    }
    if ($script:CalInfo.Slot -ge 0) {
        $script:lblEepromSummary.Text = "EEPROM Slot: $($script:CalInfo.Slot)/15 (Seq $($script:CalInfo.Seq)) | $calCount/6 Pins Calibrated"
    } else {
        $script:lblEepromSummary.Text = "EEPROM: Default Uncalibrated (0 - 3.3V assumed on A1 - A6)"
    }
}

# --- Group 3: CSV Data Logging & Auto-Save ---
$grpLog = New-Object System.Windows.Forms.GroupBox
$grpLog.Text = "3. Long-Term CSV Logging (Auto-Saves Every Sample & Prevents Windows Sleep)"
$grpLog.Location = New-Object System.Drawing.Point(14, 356)
$grpLog.Size = New-Object System.Drawing.Size(716, 145)
$script:form.Controls.Add($grpLog)

$lblCsv = New-Object System.Windows.Forms.Label
$lblCsv.Text = "CSV Log File:"
$lblCsv.Location = New-Object System.Drawing.Point(14, 28)
$lblCsv.Size = New-Object System.Drawing.Size(85, 24)
$grpLog.Controls.Add($lblCsv)

$txtCsvPath = New-Object System.Windows.Forms.TextBox
$txtCsvPath.Text = $script:LogFilePath
$txtCsvPath.Location = New-Object System.Drawing.Point(102, 25)
$txtCsvPath.Size = New-Object System.Drawing.Size(490, 26)
$grpLog.Controls.Add($txtCsvPath)

$btnBrowseCsv = New-Object System.Windows.Forms.Button
$btnBrowseCsv.Text = "Browse..."
$btnBrowseCsv.Location = New-Object System.Drawing.Point(600, 24)
$btnBrowseCsv.Size = New-Object System.Drawing.Size(100, 28)
$grpLog.Controls.Add($btnBrowseCsv)

$lblInterval = New-Object System.Windows.Forms.Label
$lblInterval.Text = "Interval (sec):"
$lblInterval.Location = New-Object System.Drawing.Point(14, 68)
$lblInterval.Size = New-Object System.Drawing.Size(88, 24)
$grpLog.Controls.Add($lblInterval)

$numInterval = New-Object System.Windows.Forms.NumericUpDown
$numInterval.Minimum = 1
$numInterval.Maximum = 3600
$numInterval.Value = 1
$numInterval.Location = New-Object System.Drawing.Point(102, 65)
$numInterval.Size = New-Object System.Drawing.Size(70, 26)
$grpLog.Controls.Add($numInterval)

$btnStartStop = New-Object System.Windows.Forms.Button
$btnStartStop.Text = "Start Logging"
$btnStartStop.Font = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
$btnStartStop.BackColor = [System.Drawing.Color]::Honeydew
$btnStartStop.Location = New-Object System.Drawing.Point(190, 60)
$btnStartStop.Size = New-Object System.Drawing.Size(175, 36)
$grpLog.Controls.Add($btnStartStop)

$script:lblSampleCount = New-Object System.Windows.Forms.Label
$script:lblSampleCount.Text = "Samples Logged: 0"
$script:lblSampleCount.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
$script:lblSampleCount.Location = New-Object System.Drawing.Point(380, 62)
$script:lblSampleCount.Size = New-Object System.Drawing.Size(320, 20)
$grpLog.Controls.Add($script:lblSampleCount)

$script:lblLastSaved = New-Object System.Windows.Forms.Label
$script:lblLastSaved.Text = "Last Auto-Save: ---"
$script:lblLastSaved.ForeColor = [System.Drawing.Color]::DimGray
$script:lblLastSaved.Location = New-Object System.Drawing.Point(380, 84)
$script:lblLastSaved.Size = New-Object System.Drawing.Size(320, 20)
$grpLog.Controls.Add($script:lblLastSaved)

$lblLogHint = New-Object System.Windows.Forms.Label
$lblLogHint.Text = "Columns: Timestamp, Cell1_V..Cell6_V, A1_V..A6_V (Auto-flushed to disk & auto-reconnects on USB drop)"
$lblLogHint.ForeColor = [System.Drawing.Color]::DimGray
$lblLogHint.Location = New-Object System.Drawing.Point(14, 112)
$lblLogHint.Size = New-Object System.Drawing.Size(688, 22)
$grpLog.Controls.Add($lblLogHint)

# --- Group 4: Excel Graph Analysis ---
$grpExcel = New-Object System.Windows.Forms.GroupBox
$grpExcel.Text = "4. Graph & Analyze in Excel"
$grpExcel.Location = New-Object System.Drawing.Point(14, 508)
$grpExcel.Size = New-Object System.Drawing.Size(716, 62)
$script:form.Controls.Add($grpExcel)

$btnGraphCurrent = New-Object System.Windows.Forms.Button
$btnGraphCurrent.Text = "Graph Current CSV in Excel"
$btnGraphCurrent.Location = New-Object System.Drawing.Point(14, 22)
$btnGraphCurrent.Size = New-Object System.Drawing.Size(220, 30)
$btnGraphCurrent.BackColor = [System.Drawing.Color]::AliceBlue
$grpExcel.Controls.Add($btnGraphCurrent)

$btnGraphExisting = New-Object System.Windows.Forms.Button
$btnGraphExisting.Text = "Select Existing CSV && Generate Excel Graph..."
$btnGraphExisting.Location = New-Object System.Drawing.Point(246, 22)
$btnGraphExisting.Size = New-Object System.Drawing.Size(310, 30)
$grpExcel.Controls.Add($btnGraphExisting)

# --- Status Bar ---
$script:lblStatus = New-Object System.Windows.Forms.Label
$script:lblStatus.Text = "Ready. Select a COM port and click Connect or Start Logging."
$script:lblStatus.Font = New-Object System.Drawing.Font("Segoe UI", 9.0, [System.Drawing.FontStyle]::Bold)
$script:lblStatus.Location = New-Object System.Drawing.Point(16, 578)
$script:lblStatus.Size = New-Object System.Drawing.Size(710, 26)
$script:lblStatus.ForeColor = [System.Drawing.Color]::DarkSlateGray
$script:form.Controls.Add($script:lblStatus)

# --- Event Handlers & Logic ---
function Update-PortDropdown {
    $script:PortItems = @(Get-SerialPortList)
    $script:cmbPorts.Items.Clear()
    foreach ($item in $script:PortItems) {
        [void]$script:cmbPorts.Items.Add($item.Display)
    }
    if ($script:cmbPorts.Items.Count -gt 0) {
        $script:cmbPorts.SelectedIndex = $script:cmbPorts.Items.Count - 1
        $script:lblDriverNote.ForeColor = [System.Drawing.Color]::DimGray
        $script:lblDriverNote.Text = "Driver Note: Windows automatically installs the Arduino Nano USB driver via Windows Update when online. If the wrong port is selected, pick your Nano's COM port above."
    } else {
        $usbIssue = Get-UsbHardwareProblem
        if ($usbIssue -eq "USB_ERROR_43") {
            $script:lblDriverNote.ForeColor = [System.Drawing.Color]::Firebrick
            $script:lblDriverNote.Text = "USB ERROR (Code 43 - Device Descriptor Request Failed): Windows cannot communicate with the USB chip. Check that 3V3/5V is not shorted, unplug the Nano completely, and plug it back in."
        } elseif ($usbIssue -eq "MISSING_DRIVER") {
            $script:lblDriverNote.ForeColor = [System.Drawing.Color]::Firebrick
            $script:lblDriverNote.Text = "DRIVER NEEDED: An unrecognized USB-Serial device (Arduino Nano CH340/FTDI) was detected without a driver! Connect to the internet and run Windows Update (Optional Updates) to install it automatically."
        } else {
            $script:lblDriverNote.ForeColor = [System.Drawing.Color]::DarkOrange
            $script:lblDriverNote.Text = "No COM ports detected. Plug in your Arduino Nano via USB. Windows 10/11 will automatically install the driver via Windows Update if not already present."
        }
    }
}

$btnRefresh.Add_Click({ Update-PortDropdown })

$btnBrowseCsv.Add_Click({
    $sfd = New-Object System.Windows.Forms.SaveFileDialog
    $sfd.Title = "Choose Where to Save Battery Voltage CSV Log"
    $sfd.Filter = "CSV Files (*.csv)|*.csv|All Files (*.*)|*.*"
    $sfd.FileName = [System.IO.Path]::GetFileName($txtCsvPath.Text)
    $initDir = Split-Path -Parent $txtCsvPath.Text
    if (Test-Path $initDir) { $sfd.InitialDirectory = $initDir }
    if ($sfd.ShowDialog($script:form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $txtCsvPath.Text = $sfd.FileName
        $script:LogFilePath = $sfd.FileName
    }
})

$script:btnConnect.Add_Click({
    if ($null -ne $script:SerialPort -or $script:WantConnection) {
        if ($script:IsLogging) {
            [System.Windows.Forms.MessageBox]::Show("Please stop logging before disconnecting.", "Logging Active", "OK", "Information") | Out-Null
            return
        }
        $script:WantConnection = $false
        Disconnect-Arduino
        $script:btnConnect.Text = "Connect"
        $script:lblStatus.Text = "Disconnected."
        $script:lblStatus.ForeColor = [System.Drawing.Color]::DimGray
        $script:lblHardwareWarning.Text = "Disconnected."
        $script:lblHardwareWarning.ForeColor = [System.Drawing.Color]::DimGray
    } else {
        if ($script:cmbPorts.SelectedIndex -lt 0) {
            Update-PortDropdown
            if ($script:cmbPorts.SelectedIndex -lt 0) {
                [System.Windows.Forms.MessageBox]::Show("No COM port found. Plug in your Arduino Nano and ensure Windows Update has installed its USB-Serial driver.", "No COM Port", "OK", "Warning") | Out-Null
                return
            }
        }
        $port = $script:PortItems[$script:cmbPorts.SelectedIndex].Port
        $script:lblStatus.Text = "Connecting to $port (Arduino Nano resets on connect)..."
        $script:lblStatus.ForeColor = [System.Drawing.Color]::RoyalBlue
        [System.Windows.Forms.Application]::DoEvents()
        if (Connect-Arduino $port) {
            $script:btnConnect.Text = "Disconnect"
            $script:lblStatus.Text = "Connected to $port. Streaming live battery voltages."
            $script:lblStatus.ForeColor = [System.Drawing.Color]::ForestGreen
        } else {
            $script:lblStatus.Text = "Failed to open $port. Check if another program (like Arduino Serial Monitor) has it open."
            $script:lblStatus.ForeColor = [System.Drawing.Color]::Firebrick
        }
    }
})

$numInterval.Add_ValueChanged({
    $ms = [int]($numInterval.Value * 1000)
    if ($null -ne $script:SerialPort -and $script:SerialPort.IsOpen) {
        [void](Send-ArduinoCommand "INTERVAL $ms" "#OK" 1000)
    }
})

$btnStartStop.Add_Click({
    if (-not $script:IsLogging) {
        $chosenPath = $txtCsvPath.Text.Trim()
        if ([string]::IsNullOrEmpty($chosenPath)) {
            $btnBrowseCsv.PerformClick()
            $chosenPath = $txtCsvPath.Text.Trim()
            if ([string]::IsNullOrEmpty($chosenPath)) { return }
        }
        $script:LogFilePath = $chosenPath

        if ($null -eq $script:SerialPort -or -not $script:SerialPort.IsOpen) {
            if ($script:cmbPorts.SelectedIndex -lt 0) {
                Update-PortDropdown
                if ($script:cmbPorts.SelectedIndex -lt 0) {
                    [System.Windows.Forms.MessageBox]::Show("Cannot start logging: No Arduino COM port detected.", "No COM Port", "OK", "Warning") | Out-Null
                    return
                }
            }
            $port = $script:PortItems[$script:cmbPorts.SelectedIndex].Port
            if (-not (Connect-Arduino $port)) {
                [System.Windows.Forms.MessageBox]::Show("Failed to open $port. Close Arduino IDE Serial Monitor if open.", "Port Busy", "OK", "Error") | Out-Null
                return
            }
            $script:btnConnect.Text = "Disconnect"
        } else {
            $ms = [int]($numInterval.Value * 1000)
            try { $script:SerialPort.WriteLine("INTERVAL $ms") } catch {}
        }

        $script:IsLogging = $true
        Set-PreventSleep $true

        $txtCsvPath.ReadOnly = $true
        $btnBrowseCsv.Enabled = $false
        $btnCalWizard.Enabled = $false
        $script:cmbPorts.Enabled = $false
        $btnStartStop.Text = "Stop Logging"
        $btnStartStop.BackColor = [System.Drawing.Color]::MistyRose

        $script:lblStatus.Text = "LOGGING ACTIVE -> $(Split-Path -Leaf $script:LogFilePath) (Windows sleep blocked; auto-saving every row)"
        $script:lblStatus.ForeColor = [System.Drawing.Color]::ForestGreen
    } else {
        $script:IsLogging = $false
        Set-PreventSleep $false

        $txtCsvPath.ReadOnly = $false
        $btnBrowseCsv.Enabled = $true
        $btnCalWizard.Enabled = $true
        $script:cmbPorts.Enabled = $true
        $btnStartStop.Text = "Start Logging"
        $btnStartStop.BackColor = [System.Drawing.Color]::Honeydew

        $script:lblStatus.Text = "Logging stopped. File saved at: $($script:LogFilePath)"
        $script:lblStatus.ForeColor = [System.Drawing.Color]::DarkSlateBlue
    }
})

$btnCalWizard.Add_Click({
    Show-CalibrationWizard
})

$btnGraphCurrent.Add_Click({
    $path = $txtCsvPath.Text.Trim()
    New-ExcelBatteryChart $path
})

$btnGraphExisting.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Title = "Select Battery Log CSV to Graph in Excel"
    $ofd.Filter = "CSV Files (*.csv)|*.csv|All Files (*.*)|*.*"
    $initDir = Split-Path -Parent $txtCsvPath.Text
    if (Test-Path $initDir) { $ofd.InitialDirectory = $initDir }
    if ($ofd.ShowDialog($script:form) -eq [System.Windows.Forms.DialogResult]::OK) {
        New-ExcelBatteryChart $ofd.FileName
    }
})

# --- Background Polling, Watchdog & Auto-Reconnect Timer ---
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 150
$timer.Add_Tick({
    if ($null -ne $script:SerialPort) {
        # 1. Check if OS COM port disappeared or SerialPort closed
        $activePorts = [System.IO.Ports.SerialPort]::GetPortNames()
        if ((-not $script:SerialPort.IsOpen) -or ($activePorts -notcontains $script:TargetPortName)) {
            Handle-UnexpectedDisconnect "Port disappeared"
            return
        }

        # 2. Read incoming serial data
        if (-not $script:InWizard) {
            Read-SerialIncoming
        }

        # 3. Heartbeat watchdog: if no data arrived for (Interval + 3.5s), probe the port
        if (($null -ne $script:SerialPort) -and (-not $script:InWizard)) {
            $timeoutSec = [double]$numInterval.Value + 3.5
            if (([DateTime]::Now - $script:LastDataTime).TotalSeconds -gt $timeoutSec) {
                try {
                    $script:SerialPort.WriteLine("GETCAL")
                    $script:LastDataTime = [DateTime]::Now
                } catch {
                    Handle-UnexpectedDisconnect "Write probe failed"
                    return
                }
            }
        }
    } elseif ($script:WantConnection -and -not [string]::IsNullOrEmpty($script:TargetPortName)) {
        # Auto-reconnect loop when unplugged and then plugged back in
        $now = [DateTime]::Now
        if (($now - $script:LastReconnectAttempt).TotalSeconds -ge 1.5) {
            $script:LastReconnectAttempt = $now
            $availablePorts = [System.IO.Ports.SerialPort]::GetPortNames()
            if ($availablePorts -contains $script:TargetPortName) {
                Start-Sleep -Milliseconds 350
                if (Connect-Arduino $script:TargetPortName) {
                    $script:btnConnect.Text = "Disconnect"
                    if ($script:IsLogging) {
                        $script:lblStatus.Text = "RECONNECTED to $($script:TargetPortName)! Resumed logging to $(Split-Path -Leaf $script:LogFilePath)."
                        $script:lblStatus.ForeColor = [System.Drawing.Color]::ForestGreen
                    } else {
                        $script:lblStatus.Text = "RECONNECTED to $($script:TargetPortName)! Live stream resumed."
                        $script:lblStatus.ForeColor = [System.Drawing.Color]::ForestGreen
                    }
                }
            }
        }
    }
})

$script:form.Add_Shown({
    Update-PortDropdown
    $timer.Start()
})

$script:form.Add_FormClosing({
    $timer.Stop()
    Set-PreventSleep $false
    Disconnect-Arduino
})

[void]$script:form.ShowDialog()
