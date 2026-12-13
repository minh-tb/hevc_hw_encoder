# Keep synthesis artifacts for both devices, and preserve synth/vivado_output.
param(
    [string]$Vivado = 'D:\Xilinx\2026.1\Vivado\bin\vivado.bat',
    [ValidateSet('6a','6c','6e','6g')][string]$Stage='6a',
    [ValidateSet('128x128','512x256')][string]$Size='128x128'
)
$ErrorActionPreference = 'Stop'

function Invoke-Phase6Synthesis([string]$Device) {
    $env:VIVADO_PART = $Device
    $dir = "build_verilator/phase6/$Stage-$Size-$Device"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $flow = Get-Content -Raw -LiteralPath 'synth/synth_vivado.tcl'
    $flow = $flow.Replace('set output_dir "synth/vivado_output"', ('set output_dir "'+$dir+'"'))
    if ($Size -eq '512x256') {
        $flow = $flow.Replace('-verilog_define {SYNTHESIS=1}', '-generic {FRAME_WIDTH=512 FRAME_HEIGHT=256} -verilog_define {SYNTHESIS=1 DEFAULT_FRAME_WIDTH=512 DEFAULT_FRAME_HEIGHT=256}')
    }
    if (!$flow.Contains('set output_dir "'+$dir+'"')) { throw 'Output directory override failed' }
    Set-Content -LiteralPath "$dir/synth.tcl" -Value $flow -Encoding ascii
    Write-Output "Running OOC for $Device at the clock in synth/hevc_encoder_top.xdc"
    & $Vivado -mode batch -source "$dir/synth.tcl" -log "$dir/run.log" -journal "$dir/run.jou" *> "$dir/console.log"
    if ($LASTEXITCODE -ne 0) {
        Get-Content -LiteralPath "$dir/console.log" -Tail 15
        throw "Vivado failed for $Device"
    }
    foreach ($report in 'utilization_synth.rpt','timing_summary_synth.rpt') {
        if (!(Test-Path -LiteralPath "$dir/$report")) { throw "Missing $report for $Device" }
    }
}

$originalPart = $env:VIVADO_PART
$originalTop = $env:TOP_MODULE
Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    $env:TOP_MODULE = 'hevc_encoder_axi_top'
    $small = 'xczu7ev-ffvc1156-2-e'
    Invoke-Phase6Synthesis $small
    $util = Get-Content -Raw -LiteralPath "build_verilator/phase6/$Stage-$Size-$small/utilization_synth.rpt"
    if ($util -notmatch '(?m)^\|\s*CLB LUTs\*?\s*\|\s*(\d+)\s*\|[^|]*\|[^|]*\|\s*(\d+)\s*\|') {
        throw 'Missing CLB LUT counts'
    }
    $used = [int]$Matches[1]
    $available = [int]$Matches[2]
    Write-Output "$small used $used of $available LUTs"
    # Keep the device fallback independent of setup slack. A timing miss
    # must still fail this run, even when Vivado exits successfully.
    $failed = @()
    foreach ($device in @($small,'xczu19eg-ffvb1517-2-e')) {
        if ($device -ne $small) {
            if ($used -le $available) { break }
            Invoke-Phase6Synthesis $device
        }
        & python -B scripts/check_phase5_timing.py "build_verilator/phase6/$Stage-$Size-$device/timing_summary_synth.rpt"
        if ($LASTEXITCODE -ne 0) { $failed += $device }
    }
    if ($failed.Count) { throw "OOC setup check failed on $($failed -join ', ')" }
} finally {
    Pop-Location
    $env:VIVADO_PART = $originalPart
    $env:TOP_MODULE = $originalTop
}
