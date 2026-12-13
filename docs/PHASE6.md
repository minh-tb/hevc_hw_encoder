# Phase 6 Main10 implementation log

## 6A — CABAC storage and control

The reference is 8ca0897. The pre6a and gate6a runs each reproduced all 19 results in [the Phase 5 fixture](phase5_integration.json) including the input, bitstream and both reconstruction hashes. HM 18.0 max_diff was zero in every case.

Each of the two 65,536-entry banks stores 18-bit records. Bits 17:16 select regular context, bypass run, termination or PCM in that order. Bits 15:12 hold the bypass run length minus one. Bypass bits replay from bit zero upwards. Regular records store an 8-bit context and its bin. PCM records carry one unsigned 10-bit sample. A pending register coalesces up to twelve bypass bits. Sealing commits its tail. The 17-bit length permits a completely full bank.

- The synthetic test replayed 243,717 events including three regular and 25 bypass bins per coefficient, four complete 32×32 PCM blocks, stalls and full-bank wrap.
- The real coefficient generator encoded 6,144 levels of magnitude 1023 in 130,779 bins using 20,527 records. This tests capacity independently of profile limits.
- The arithmetic restart test preserved all 186 contexts. The new CSR addresses are 0x40 for coding mode, 0x44 for layout and 0x48 for sticky errors. The controls reset to zero. Reserved mode 3 and tiles with WPP reject START. At this checkpoint only transport and configuration are implemented.
- XSim passed 1,266 CABAC bytes, 10/10 reset and 10/10 bit-bash checks. The separate CSR bench verified old addresses, byte strobes, busy lockout and invalid START. All 14 legacy tests passed and all 66 IP copies matched.
- Vivado 2026.1 full AXI wrapper OOC at 128×128, xczu7ev, 6.667 ns. WNS +0.076 ns, TNS 0, 0/475,087 failing setup endpoints, zero unconstrained internal endpoints. 203,874 LUTs, 127,828 registers, 121 BRAM tiles and 211 DSPs. These are post-synthesis measurements.

### Reproduction

Run the first integration command on the reference revision and the second on 6A. Keep the same Foreman input and use Vivado 2026.1 on PATH.

```powershell
python -B scripts/phase5_integration.py --name pre6a
python -B scripts/phase5_integration.py --name gate6a
python -B scripts/phase6_checks.py --units --reference pre6a gate6a
python -B scripts/run_all_flaw_tb.py
python -B uvm/run_uvm_suite.py --simulator xsim --all
python -B scripts/phase5_units.py --xsim
./scripts/phase6_ooc.ps1 -Stage 6a
```

## 6B — Transquant bypass

Set 0x40 bits 1:0 to 2 for exact coding. Context 185 precedes skip on every leaf. The raw pair path covers 4×4 through 32×32 TUs in both directions. Protected CUs retain ordinary Main10 intra reference preparation and delta-QP syntax. Transform skip, scaling, rounding, sign hiding and rate-based coefficient suppression are inactive on those CUs. A protected Merge can promote to skip only after its Y, Cb and Cr residuals are all zero.

Each reconstruction bank carries one protection flag per 8×8 CU region. Deblocking computes the full two-sided result and masks destinations by sample owner. Current, left, top and corner masks follow deferred border updates. SAO leaves protected centres unchanged and excludes them from the histogram and EO distortion sums. They still enter the sliding window as neighbor samples.

The 128×128 Foreman I/P/B test at QP22 produced 54,277 bytes and reproduced all 73,728 source samples in both RTL and HM. The four disabled-feature QPs retained their legacy hashes. A directed policy override alternated protected 32×32 regions to test the filter and syntax paths independently of adaptive selection. With AQ, hierarchical B, two references, LT, WP, uploaded scaling lists and DDR stalls, HM matched the entire reconstruction. All 36,864 protected samples matched the input. The alternating 0/1023 fast test was source-exact. The Rice/EG oracle checked 30,660 symbol, base-level and Rice parameter combinations over signed magnitudes up to 1023.

Run these commands from the repository root. Set PHASE6_BUILD to relocate the stream and Foreman build directories.

```powershell
python -B scripts/phase6_checks.py --units
python -B scripts/phase6_foreman.py --name check6b
python -B scripts/phase6_stream.py --fast --name fast6b
python -B scripts/phase6_stream.py --fast --name edges6b --pattern edges --args +P5=5f +GOP=2 +ZERO_L1 +STALL_DPB
python -B scripts/phase6_stream.py --mixed --mode 1 --width 128 --height 128 --name mixed3 --qp 32 --args +P5=5f +GOP=2 +STALL_DPB +ZERO_L1
```
