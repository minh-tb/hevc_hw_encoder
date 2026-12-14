# Reproduce the Phase 6 stream and regression gates on the current RTL.
# Put Vivado 2026.1 on PATH for XSim, set PHASE6_BUILD to move the large artifacts.
param([ValidateSet('legacy','streams','units','summary')][string]$Group='units')
$ErrorActionPreference='Stop'
function Invoke-Gate {
    & python -B -u @args
    if($LASTEXITCODE){ throw "Gate failed: $args" }
}
Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    if (!$env:PHASE6_BUILD) {
        $env:PHASE6_BUILD=Join-Path (Get-Location) 'build_verilator/phase6'
    }
    switch ($Group) {
        units {
            Invoke-Gate scripts/phase6_checks.py --units
            Invoke-Gate scripts/phase5_units.py
            $flaws = @(Invoke-Gate scripts/run_all_flaw_tb.py)
            $flaws
            if (@($flaws -match '^D-\d+.*\|\s*PASS \(100%\)\s*$').Count -ne 14) {throw 'Legacy test failures'}
            Invoke-Gate uvm/run_uvm_suite.py --simulator xsim --all
            Invoke-Gate scripts/phase5_units.py --xsim
        }
        legacy {
            Invoke-Gate scripts/phase5_integration.py --name "$env:PHASE6_BUILD/final_legacy" --jobs 3
            Invoke-Gate scripts/phase6_checks.py --reference "$env:PHASE6_BUILD/final_legacy"
        }
        streams {
            Invoke-Gate scripts/phase6_foreman.py --name gate6g --jobs 3
            Invoke-Gate scripts/phase6_stream.py --fast --name final_tiles --width 512 --height 256 --frames 3 --mode 0 --layout 01010001 --args +STALL_DPB +STALL_OUT +P5=17 +GOP=2
            Invoke-Gate scripts/phase6_stream.py --fast --name final_grid --width 512 --height 256 --frames 1 --mode 0 --layout 01010000 --args +STALL_DPB +STALL_OUT
            Invoke-Gate scripts/phase6_stream.py --fast --name final_uneven --width 576 --height 192 --frames 1 --mode 2 --pattern split --layout 01010102 --args +STALL_DPB +STALL_OUT
            Invoke-Gate scripts/phase6_stream.py --name final_one_column --fast --mode 8 --height 192 --frames 1 --args +STALL_DPB +STALL_OUT
            Invoke-Gate scripts/phase6_stream.py --fast --name final_wavefront --height 192 --width 192 --frames 3 --mode 10 --layout 0 --pattern split --args +STALL_DPB +STALL_OUT
            Invoke-Gate scripts/phase6_stream.py --fast --name final_combined --height 192 --width 192 --frames 3 --mode 10 --layout 102 --pattern split --args +STALL_DPB +STALL_OUT +GOP=2 +P5=5f
        }
        summary {
            Invoke-Gate scripts/phase6_checks.py --reference "$env:PHASE6_BUILD/final_legacy"
            Invoke-Gate scripts/phase6_report.py
        }
    }
} finally {
    Pop-Location
}
