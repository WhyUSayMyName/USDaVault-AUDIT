# PoC suite — USDaVault Security Review

Reproducible Foundry proofs-of-concept for the findings in [`../USDaVault-Security-Review.md`](../USDaVault-Security-Review.md).

Both suites compile under the production compiler (`solc 0.8.26`, EVM Cancun) and reproduce the relevant logic **verbatim** from the source, with inline `USDaVault.sol:<line>` references. `FullMath.mulDiv` is reduced to plain `mulDiv` — numerically identical for the bounded inputs used here. Each suite carries a **canary** test proving its detector fires on a real defect (so the passing invariants are not vacuous).

## Run

```bash
forge install foundry-rs/forge-std        # v1.16.1 (only dependency)
FOUNDRY_FUZZ_RUNS=2000 forge test -vv
```

Expected: **11 tests passed; 0 failed.**

## What each test proves

### `NavClampAndPegPoC.t.sol` — price / peg cluster (M-01, M-02, M-03, L-01)

| Test | Proves |
|---|---|
| `test_M02_depegOverstatesNav` | A real USDT depeg below the band makes NAV value USDT at the band floor → overstated (logs +25,000 USDC on a 1M USDT leg). |
| `test_M02_usdcFastPathExtractsExcess` | The overstatement is extractable: a USDC fast-path exiter is overpaid from real idle USDC, diluting stayers (logs +12,500 USDC for a 50% holder). |
| `test_M01_unboundedBandDisablesClamp` | `setPegBand` with a wide nonzero band makes the peg gate always pass and the clamp inert → NAV tracks a manipulated spot again. |
| `test_M01_loGtHiBricksDeposits` | `pegLow > pegHigh` is accepted and makes the peg gate unsatisfiable → deposit DoS. |
| `test_M01_zeroLowIsTheOnlyImplicitGuard` | The *only* implicit bound is `pegLow != 0`; everything else is unchecked. |
| `test_M03_withdrawWorksWhilePausedDuringDepeg` | While paused, `deposit` reverts but the overstated `withdraw` still executes → no exit brake. |
| `test_Z_canary_noOverstatementInsideBand` | Canary: inside the band the clamp is a no-op (the M-02 assertions are meaningful). |

### `FeeRetentionConservationPoC.t.sol` — C1 withdraw conservation (disproven hypothesis)

| Test | Proves |
|---|---|
| `testFuzz_S3_conservationNeverUnderflows` | 2,000 fuzz runs: `got0 ≥ surplus0` always (no underflow), `userFee + retainedSurplus == f0` exactly, payout = `principal + userFee`. |
| `test_S1_singlePositionConservation` | Worked single-position example with exact conservation. |
| `test_S2_fullExitTakesAllFees` | Sole holder (`shares == supply`) takes 100% principal + fees; surplus = 0. |
| `test_Z_canary_underflowIfSettledBelowSnapshot` | Canary: if the pool ever settled 1 wei **less** than the `_positionFees` snapshot, the subtraction underflows — proving the safety rests on the exact-equality invariant (which is verified against `v4-core` `Position.sol:94` in the report's Appendix C). |

## Notes

- These are **logic-faithful unit models**, not a full vault deployment. Findings that require the complete Uniswap v4 stack (M-04 churn dynamics) are argued analytically in the report and backed by source-level verification (Appendix C) rather than a runtime PoC.
- `out/`, `cache/`, and `lib/` are git-ignored; run `forge install foundry-rs/forge-std` after cloning.
