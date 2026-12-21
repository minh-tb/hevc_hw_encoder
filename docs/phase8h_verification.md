# Phase 8H combined screen-content verification

The [17 combined cases](phase8h_combined.json) cover 43 pictures, 906 IBC selections, 426 Palette selections, 1,073 escape levels and 432 temporal PUs. The stock HM-16.21+SCM-8.8 decoder matched all 679,936 reconstructed bytes. A separately instrumented decoder agreed on the selections by picture, the reconstructed samples and all 612,084 CABAC bins.

## Fractional bi-prediction

An 8-bit 4:4:4 B picture failed on a single 8×8 block at (40,48). All 136,622 bins agreed, yet 187 luma and chroma samples differed. Tracing merge index 3 showed that both implementations derived L0 = (−32,−97) and L1 = (32,97) in quarter-pel units. SCM discarded L1 and the RTL kept it.

H.265 §8.5.3.2.1, equations 8-102 and 8-103, requires L0-only prediction on an 8×8 bi-predictive block with two versions of the current picture when both vectors are fractional and the motion pairs differ. Identical motion requires equal vectors and equal reference POCs. This encoder keeps PPS deblocking enabled, so equation 7-40 makes the two-version condition true when IBC is enabled. Active reference pictures have distinct DPB slots. The hardware compares slot identity across lists.

The RTL applies the rule after merge-list construction to retain the signalled index. It clears the unused L1 vector and reference before motion compensation and storage. During explicit search it rejects the ineligible bi cost while keeping the separate L0 and L1 trials. With zero L1 MVD it tests both predictors before ranking them. The separate 8×4 and 4×8 restrictions remain in place.

After the fix, mode selection chose a different partition. The full bench checks the original index and vector pair before RDO so an alternate winning mode cannot hide missing activation. Both decoders matched the corrected stream and all 135,601 bins. The combined matrix observed 172 restricted merge candidates and 294 restricted explicit trials. These counts include evaluated candidates. They are separate from final coded CU counts.

## Combined coverage

* Six lossless three-picture cases cover monochrome, 4:2:0 and 4:4:4 at 8 and 10 bits. All three pictures in each case contain IBC and Palette. The decoder sees P syntax at IDR with only the current picture in L0, a P picture at POC 2 and a B picture at POC 1 with L0 = [0, 2, 1] and L1 = [2, 0].
* Of the 906 copies, 695 occur at IDR, 129 in subsequent P pictures and 82 in B pictures. All 211 post-IDR copies occur in weighted slices. The bench checks the forwarded sample against the IBC output. A 30-case header bench with distinct list, reference and component weights verifies that current-picture weights are absent, including with zero L1 MVD.
* Six lossy fixtures combine screen colours, repeated texture and directional stripes. The 4:4:4 8-bit case selects 24 Palette CUs and 11 copies, with 33 intra RDPCM blocks and 364 inverse CCP operations. At 10 bits the corresponding counts are 30, 11, 66 and 436. In these two fixtures the copies are in the IDR picture. The lossless fixtures separately require weighted-slice copies in P and B pictures.
* Four more cases exercise WPP, dependent segments at row starts, tiles and independent slices with randomized backpressure. The matrix observed 28,672 surface writes and 1,829 DDR reads. The test checks entry offsets from independently escaped arithmetic bytes, raster segment addresses and exact pre-filter reconstruction on lossless streams.
* Directed tests cover 4,097 vector combinations with 691 restrictions including the original failing pair. The final source lock passed 193 extended benches, 11 legacy directed tests and 62 Python tests. Both Vivado IP catalogs passed, and each package matched all 110 source files by SHA-256. The register reset and bit-bash results were 10/10 on v1 and 14/14 on v2 with no scoreboard, assertion or UVM errors.

## Regression and synthesis

The 19 legacy streams, 17 conformance streams and four AXI sequences retained Main10 v1/v2 parity. All 16 RExt streams (48 frames) decoded with zero sample difference. The AXI matrix passed 164 decodes across 144 ordered pairs, 18 RExt settings, 178 invalid starts and a return to Main10. The 78 accepted SCC control settings, six temporal controls, IBC surface and prediction tests, and all 31 Palette results reproduced the 8G manifests.

Both HM 18.0 and stock SCM independently re-decoded the 388 non-SCC runs (626 frame intervals) against the [8B baseline](phase8b_baseline.json). The 136×136 and 1920×1080 checks matched exactly. The 1080p Main10 wrappers produced identical 2,119,033-byte streams and identical 6,220,800-byte reconstructions. The 12-bit 4:4:4 reconstruction matched all 12,441,600 input bytes, including 4,660,512 samples above 1023. The SCC streams use SCM for decoding.

An additional 1920×1080 v2 OOC checkpoint on `xczu7ev-ffvc1156-2-e` measured +0.212 ns WNS, 0.000 ns TNS and 0 / 440,345 failing setup endpoints at 150 MHz. The register path estimate was 154.919 MHz. The design used 206,776 LUTs, 121,136 registers, 127.5 BRAM tiles, 68 URAMs and 262 DSPs with no latches or critical warnings. The final 8I checkpoint covers both wrappers.

## Reproduction

Run the [8G checks](phase8g_verification.md) first with the same external build directory and decoder paths. The combined tests use separate stock and instrumented SCM decoders.

```powershell
python -B scripts/scc_integration.py --build-dir $build --scm-decoder $stockDecoder --trace-decoder $traceDecoder
python -B scripts/scc_baseline.py $build --formats --reference docs/phase8b_baseline.json --scm-decoder $stockDecoder
python -B scripts/scc_baseline.py $build --formats --reference docs/phase8b_baseline.json --redecode $hmBuild
```
