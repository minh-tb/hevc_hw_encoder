# Phase 8A verification baseline

The starting revision is `c382134` on `implement_remaining_algorithm`. This stage adds verification tooling only. SCC reference streams come from SCM, so their activation counts establish fixture coverage. Hardware SCC acceptance requires separate RTL encodes.

## Reference codec

`scripts/scm_reference.py` exports `HM-16.21+SCM-8.8` at `f9f83a027b4bc33b60ebac4ed72a00d3fe2a6d93`. It instruments an isolated decoder at the binary arithmetic decoder and committed CU reconstruction points. The installed HM 18.0 tree is used read-only. Eight reference streams cover all six supported sampling/depth combinations plus low-delay and random-access encoding with adaptive colour transform disabled.

The instrumented and stock decoders both reproduced the encoder's reconstruction exactly. The [SCM manifest](phase8a_scm.json) records each input, bitstream, reconstruction and trace SHA-256.

| Sequence family | Streams | Pictures | Current-picture list selections | Palette CUs |
|---|---:|---:|---:|---:|
| Intra configuration | 6 | 6 | 248 | 12 |
| Low delay | 1 | 5 | 42 | 1 |
| Random access | 1 | 17 | 38 | 2 |
| Total | 8 | 28 | 328 | 15 |

The 1,351,680 planar bytes matched exactly. The decoder traces contain 17,788 regular bins, 35,351 bypass bins and 112 termination bins. For each inter PU, a selection means one active list whose selected reference has the current picture's POC. A zero-width bypass operation contributes no bins.

Rebuild with CMake, MinGW and Python 3.12 from the repository root. Set `$scm` to a fresh directory outside the checkout. Use `--stock` with an independent, unmodified SCM decoder executable for the second comparison.

```powershell
python -B scripts/scm_reference.py $scm --build --jobs 4 --check docs/phase8a_scm.json --stock $stockDecoder
python -B -m unittest discover -s scripts/tests
```

## Cycle and pixel baseline

[The baseline](phase8a_baseline.json) uses the existing 7A–7I stream and reconstruction digests. The frame interval is measured from the core CTU raster frame-start event to the synchronized frame-done pulse in 10 ns testbench cycles. It excludes input staging. The sequence of intervals is in coding order. AXI-only cases use HM output for the reconstruction digest. Core cases compare the RTL reconstruction directly, applying the display window where needed.

HM 18.0 re-decoded all 388 archived streams, covering 626 frames with exact planar sizes and zero maximum sample difference. The baseline includes 80 Main10 cases across the wrappers, 75 base format cases, 29 RDPCM cases, 18 CCP cases, 164 no-reset format outputs, 16 integrated RExt streams and six ceiling cases. Source material came from the 7I archive plus 14 full-CTU 7H integration cases. The two partial-CTU integration cases use the corrected 7I results. All 2,268 entries of the 7I evidence manifest and all 727 entries of 7H matched SHA-256. Both 7I synthesis snapshots matched the 90 current RTL and header files after newline normalization. The live IP mirrors were checked byte for byte. The only differences between 18 of the archived source files and the current checkout were line endings.

To check a new run, set `$build` to the parent of `legacy`, `v1`, `v2` and the format result directories. The optional `--redecode` directory is for an isolated build of the installed HM decoder with the existing component-safe debug-dump adjustment.

```powershell
python -B scripts/extended_checks.py --build-dir $build --compare
python -B scripts/scc_baseline.py $build --formats --reference docs/phase8a_baseline.json --redecode $decoderBuild
```

For Main10 alone, omit `--formats`. Only 8B may use `--rebaseline-v2` with `--reference` and a new `--save` path. This allows changed v2 latencies while preserving the frame count, v1 cycles and all digests. Later stages must compare against the accepted 8B intervals.

## Verification checks

- Python unit tests passed 45/45. They include refusal of negative setup slack for either live wrapper, missing or duplicate timing endpoints, malformed CABAC events, missing frames and unauthorized cycle changes.
- The directed runner passed 114 Icarus and 19 ModelSim cases. The earlier unit runners passed nine and eleven cases. The HM 18.0 12-bit probe matched 12,288 bytes and contained 4,602 samples above 1023.
- XSim UVM reset and bit-bash checks passed 10/10 each for v1 and 14/14 each for v2. Both scoreboard error counts and SVA failure counts were zero.
- Each wrapper passed 19 fresh legacy and 17 conformance cases plus four AXI sequences, including the crop case. All 80 fresh runs matched the saved digests and all 220 measured frame intervals matched exactly. All four Phase 4D digests were intact.

## Timing triage

Vivado 2026.1 reopened the 7I v2 synthesis checkpoint for `xczu7ev-ffvc1156-2-e` at 1920×1080. The setup summary reports WNS −1.814 ns, TNS −124.736 ns and 230 failing endpoints out of 446,180. The worst register path gives an estimated 117.911 MHz using `1000 / (6.667 - slack_ns)`. This is an OOC synthesis estimate with 0.200 ns setup uncertainty. The OOC clock has no assigned physical clock buffer, so clock delay and skew remain uncharacterized.

| Source | Destination | Failing endpoints | Worst slack (ns) |
|---|---|---:|---:|
| Effective QP | RDPCM forward quantizer DSP | 48 | −1.814 |
| FME tile index | FME SAD stage 1 | 128 | −0.387 |
| MC PU select | Reconstruction prediction RAM | 12 | −0.341 |
| TU component | RDPCM inverse quantizer DSP | 42 | −0.224 |

The endpoint table produced by the clock-scoped report has SHA-256 `8c9662c21f29dec45e6e52a745065ccc283d208e42afee42d9b7abf13cf5527d`. The 12 prediction RAM failures are split between two banks, nine and three.

Run Vivado from an external working directory and use absolute paths for the script, checkpoint and reports. Use `--characterize` only for a failing historical v2 checkpoint. New v2 reports must pass the same setup gate as v1. The original v1 snapshot passed with WNS +0.318 ns, TNS 0.000 ns and zero failing setup endpoints.

```powershell
vivado -mode batch -source $repo/synth/setup_paths.tcl -tclargs $checkpoint $reports
python -B $repo/scripts/setup_coverage.py $reports --extended
python -B $repo/scripts/check_main10_ooc.py $snapshot --extended
```
