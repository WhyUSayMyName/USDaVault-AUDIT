# USDaVault — Independent Security Review

A full, reproducible security review of **USDaVault** — an ERC-4626 yield-bearing stablecoin vault that supplies concentrated USDC/USDT liquidity on Uniswap v4 across four positions (a full-range backstop + three hook-driven percentile bands), with oracle-free peg-clamped NAV, donation-proof accounting, off-pool rebalancing, and a dual-token exit — plus its companion Uniswap v4 distribution hook.

> Manual review · invariant-driven threat modelling · **fuzzed Foundry PoCs** · source-level verification against the real Uniswap v4 libraries.

---

## Outcome

**Repository Risk Score: 6 / 10 — 🟡 MEDIUM** · No critical/high · No permissionless fund-drain.

| Severity | Count | IDs |
|---|---|---|
| 🟡 Medium | 4 | M-01 · M-02 · M-03 · M-04 |
| 🔵 Low | 5 | L-01 · L-02 · L-03 · L-04 · L-05 |
| ⚪ Info | 6 | I-01 … I-06 |

The findings form one coherent cluster — the **price-protection & emergency-control surface**:

- **M-01** `setPegBand` has no bounds → a one-transaction kill-switch for the price defense.
- **M-02** symmetric NAV clamp overstates share value during a real USDT depeg; the USDC fast-path exit extracts it.
- **M-03** pause does not cover `withdraw` → no emergency brake on the exit path M-02 abuses.
- **M-04** the hook distribution can be skewed (via real, fee-paying swaps) to force rebalance churn.

Two loss hypotheses were **formally disproven / verified-safe** with PoCs and source-level checks:

- **Fee-retention underflow / over-pay (C1 withdraw):** disproven — conservation exact, no underflow across 2 000 fuzz runs; the keystone invariant verified byte-for-byte against `v4-core` `Position.update`.
- **Reentrancy:** verified-safe — one guard spans the whole compound op, `OnlySelf` helpers, two-sided swap guard, `onlyPoolManager` hook callbacks.

➡️ **Full report: [`USDaVault-Security-Review.md`](./USDaVault-Security-Review.md)**

---

## Repository layout

```
USDaVault-Security-Review/
├── README.md                         ← you are here
├── USDaVault-Security-Review.md       ← the full review (findings, methodology, PoC results, appendices)
├── REMEDIATION.md                     ← consolidated fixes with code, prioritised
└── poc/                               ← runnable Foundry proofs-of-concept
    ├── foundry.toml
    ├── README.md
    └── test/
        ├── NavClampAndPegPoC.t.sol        — M-01 / M-02 / M-03 / L-01  (7 tests, incl. canary)
        └── FeeRetentionConservationPoC.t.sol — C1 conservation (4 tests, fuzz + canary)
```

## Reproduce the PoCs

```bash
cd poc
forge install foundry-rs/forge-std       # v1.16.1
FOUNDRY_FUZZ_RUNS=2000 forge test -vv
# 11 tests passed; 0 failed
```

Selected real output:

```
[PASS] test_M02_depegOverstatesNav()
        NAV overstatement (USDC, 6dp): 25000.000000
[PASS] test_M02_usdcFastPathExtractsExcess()
        A overpaid by (USDC): 12500.000000
[PASS] testFuzz_S3_conservationNeverUnderflows(...) (runs: 2000)
[PASS] test_Z_canary_underflowIfSettledBelowSnapshot()
```

See [`poc/README.md`](./poc/README.md) for what each test proves.

---

## Methodology (one-paragraph)

Full static read of both contracts → derive load-bearing invariants → ask which unprivileged actor can perturb them for a token-unit loss or a non-converging NAV jump → promote the surviving high-value hypotheses to fuzzed Foundry PoCs (each with a canary) → verify every dependency-level assumption against the actual cloned Uniswap v4 source. Analysis classes: reentrancy, arithmetic/precision, oracle, state/access-control, CLM patterns, slippage/MEV.

## Disclaimer

Independent review of a **public** source release, for educational/portfolio purposes. Not a guarantee of security. No live system was attacked; all dynamic testing ran against logic-faithful copies in a local sandbox. Severity ratings are the reviewer's assessment, not a determination by the protocol team.

**Reviewer:** `WhyUSayMyName` · June 2026
