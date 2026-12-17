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
            Invoke-Gate scripts/run_all_flaw_tb.py
            Invoke-Gate uvm/run_uvm_suite.py --simulator xsim --all
            Invoke-Gate scripts/phase5_units.py --upload-only
        }
        legacy {
            Invoke-Gate scripts/phase5_integration.py --name "$env:PHASE6_BUILD/final_legacy" --jobs 3
            Invoke-Gate scripts/phase6_checks.py --reference "$env:PHASE6_BUILD/final_legacy"
        }
        streams {
            Invoke-Gate scripts/phase6_foreman.py --name gate6g --jobs 3
            Invoke-Gate scripts/phase6_stream.py --suite
        }
        summary {
            Invoke-Gate scripts/phase6_checks.py --reference "$env:PHASE6_BUILD/final_legacy"
            Invoke-Gate scripts/phase6_report.py
        }
    }
} finally {
    Pop-Location
}
