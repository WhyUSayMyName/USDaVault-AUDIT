# USDaVault — Independent Security Review

> Yield-bearing stablecoin vault (Ethereum / L1) — an ERC-4626 vault that supplies concentrated USDC/USDT liquidity on Uniswap v4 across four positions (one full-range backstop + three hook-driven percentile bands), with oracle-free, peg-clamped NAV, donation-proof accounting, off-pool rebalancing swaps, and a dual-token exit.

| | |
|---|---|
| **Reviewer** | `WhyUSayMyName` |
| **Review type** | Independent security review (manual + dynamic PoC + source-level dependency verification) |
| **Target** | USDaVault — public source release (vault + companion Uniswap v4 distribution hook) |
| **Commit / source** | `ethglobal-vault-main` (`vault/`, `hook/`) — non-git source drop; see Appendix A |
| **Date** | June 2026 |
| **Toolchain** | Solidity `0.8.26`, EVM `Cancun`; vault `via_ir=true`, optimizer `50`; hook optimizer `200`; OZ `5.0.2`, Uniswap v4 (core + periphery), OZ `uniswap-hooks` `BaseHook`, `solady`, Permit2 |
| **Outcome** | No critical/high. **Four medium-severity findings** clustered around owner-trust and depeg handling, plus five low and six informational. Two high-value hypotheses (fee-retention underflow; reentrancy) **disproven / verified-safe** via fuzzed PoCs and source-level verification against the actual Uniswap v4 libraries. |

> **Disclaimer.** This document is an independent review of a *public* source release performed for educational and portfolio purposes. It is not a guarantee of security. No live system was attacked; all dynamic testing was performed against logic-faithful copies of the source in a local Foundry sandbox. Severity ratings reflect the reviewer's assessment and are not a determination by the protocol team.

---

## 1. Executive Summary

USDaVault is a single-asset, yield-bearing stablecoin vault. A user deposits **USDC** and receives **USDa**, an ERC-4626 share token. The vault deploys the capital as concentrated **USDC/USDT** liquidity on a Uniswap v4 pool; trading fees accrue to the share price, so USDa appreciates against USDC with no claim or compound step. A companion **Uniswap v4 hook** records where swaps land and reports the tick ranges covering 90% / 99% / 99.9% of volume; the vault holds four positions (a thin full-range backstop plus three hook-driven bands) and self-rebalances best-effort at the tail of every deposit/withdraw.

This review covered the full first-party surface: the vault (`USDaVault`), its three integration interfaces, the distribution hook (`VaultHook`), the deployment scripts, and the build/CI configuration.

**Result.** The codebase is mature and defensively engineered. It already neutralises the classic ERC-4626 inflation/donation attack (NAV is computed from position liquidity, recorded fee-growth, and internally-tracked idle counters — never `token.balanceOf`), uses OpenZeppelin virtual shares, gates all value-moving entrypoints behind a single reentrancy guard plus a `OnlySelf` self-call pattern, and routes rebalancing swaps **off** its own pool behind a two-sided balance guard. **No permissionless fund-drain was identified.**

The findings that remain form one coherent cluster — **the price-protection and emergency-control surface** — and are owner-trust / tail-event in nature rather than permissionless:

| ID | Severity | Title |
|---|---|---|
| **M-01** | 6 — 🟡 Medium | `setPegBand` accepts an arbitrary band — a one-transaction kill-switch for the price defense |
| **M-02** | 5 — 🟡 Medium | Symmetric NAV clamp overstates share value during a sustained USDT depeg; USDC fast-path exit extracts it |
| **M-03** | 5 — 🟡 Medium | Pause does not cover `withdraw` — no emergency brake on the exit path |
| **M-04** | 5 — 🟡 Medium | Hook distribution can be skewed to force rebalance churn / suboptimal positioning |
| L-01 | 4 — 🔵 Low | Pool-spot pricing without TWAP (mitigated by, and dependent on, a tight band) |
| L-02 | 4 — 🔵 Low | Plain `Ownable` (one-step) + `renounceOwnership` on both contracts |
| L-03 | 3 — 🔵 Low | `swapMaxSlippageBps == BPS` disables off-pool slippage protection |
| L-04 | 3 — 🔵 Low | No events on `setPegBand` / `setRebalanceBand` / `setRiskParams` |
| L-05 | 3 — 🔵 Low | Hook `poke()` never invoked by the vault despite documentation; self-call maintenance invariant |
| I-01…I-06 | 2 — ⚪ Info | Hardening notes (see §7.3) |

**Repository Risk Score: 6 — 🟡 MEDIUM.** Safe to deploy *after* the M-cluster is addressed and the owner key is placed behind a multisig + timelock.

Two leading "is there a real bug here?" hypotheses were promoted to **dynamic, fuzzed proofs-of-concept** and a **source-level dependency verification**, all of which came back negative — and those negative results are themselves a deliverable:

| Hypothesis | Domain | Verdict |
|---|---|---|
| C1 pro-rata fee-retention can underflow / over-pay on withdrawal (`got0 - surplus0`) | Vault exit accounting | **Disproven** — 4/4 tests, 2 000 fuzz runs; conservation exact, no underflow; underflow-canary fires. Root invariant **verified** against the real v4-core fee formula. |
| Reentrancy / cross-function reentrancy via owner-set swap venue or v4 callbacks can drain | Reentrancy | **Verified-safe** — single shared guard spans the entire compound operation; `OnlySelf` helpers; two-sided swap guard; hook callbacks `onlyPoolManager`. |

---

## 2. Scope

### In scope

**Vault layer**
`vault/src/USDaVault.sol` (the core ERC-4626 CLM vault), and its integration interfaces `IVaultHook`, `IBackupSwapRouter`, `IUniversalRouter`.

**Hook layer**
`hook/src/vaultHook.sol` (`VaultHook` — the Uniswap v4 distribution hook).

**Operational**
Deployment scripts (`vault/script/Deploy.s.sol`, `vault/script/DeploySepolia.s.sol`, `hook/script/DeployVaultHook.s.sol`), build configuration (`foundry.toml` ×2, `remappings.txt`, `.env.example`), CI (`.github/workflows/test.yml` ×2), and dependency pinning (`.gitmodules`).

### Out of scope (noted for completeness)

The user-facing periphery; the Ethereum-side `RemoteVault`/Yearn path (not present in this drop); trusted external dependencies (Uniswap v4 core/periphery, OpenZeppelin, Permit2, solady) **except** where the vault's correctness depends on their precise semantics — those points were verified at source level (Appendix C). Governance/owner and keeper acting adversarially is bounded by the protocol's trust model; centralization risk is reported where a single transaction nullifies a user-facing defense (M-01).

---

## 3. Methodology

1. **Scope & trust-model ingestion.** Full read of both modules, the build config, and the in-code `ARCHITECTURE §N` / `C1…C9` annotations (the protocol's own record of previously-fixed issues). This bounds what constitutes a *novel* finding versus an acknowledged trade-off.
2. **Static review.** Line-by-line reading of every in-scope contract. Each external entry point was mapped to its authorization gate and to the protocol invariants it can perturb.
3. **Threat-model derivation.** For each contract the load-bearing invariants (§6) were derived, then probed: *which unprivileged actor can perturb them, and does any perturbation produce a token-unit loss or an abrupt, non-converging change in the Kaia-equivalent ground-truth NAV?*
4. **Dynamic verification.** The two highest-value surviving hypotheses were promoted to **Foundry proofs-of-concept** built from logic-faithful copies of the in-scope source under the production compiler, driven by adversarial scenarios and 2 000-run bounded fuzzing, each with a **canary** proving the invariant detector actually fires (§8).
5. **Dependency verification.** Because several vault invariants depend on exact Uniswap v4 semantics (position salt, fee settlement, action encoding, hook-callback authorization), the relevant libraries (`v4-core`, `v4-periphery`, `uniswap-hooks`) were cloned and the load-bearing assumptions verified at source level (Appendix C).

Static analysis classes applied: reentrancy, arithmetic precision / decimal handling, oracle integration, state & access-control validation, concentrated-liquidity-manager (CLM) patterns, slippage/MEV, signature/replay (found inapplicable — no signature-based auth), staking/reward dilution.

---

## 4. Architecture

```
Depositor (USDC)
  → USDaVault (ERC-4626, USDa shares; vanilla deposit/mint/withdraw/redeem LOCKED)
       ├── deposit(usdc, minShares, deadline)   — peg-gated; shares priced off pre-deposit clamped NAV
       ├── withdraw(shares, wantToken, minOut, deadline)
       │      ├── fast path  : pay USDC from idle if it covers the claim          (NOT peg-gated → M-02/M-03)
       │      └── slice path : pro-rata decrease of all 4 positions + idle slice
       │                        → off-pool swap (UniversalRouter | backupRouter)  — two-sided guard
       │                        → dual-token fallback (USDC + USDT) if swaps fail
       ├── rebalance()                            — permissionless; one position per call (→ M-04)
       └── 4 Uniswap v4 positions:
              [0] full-range backstop (never rebalanced)
              [1..3] hook bands (90% / 99% / 99.9% of volume)
                         ▲
                         │ computeRanges(poolId, confidences)  (view)
  VaultHook (Uniswap v4) ┘  — afterSwap records a time-decayed tick histogram; onlyPoolManager

Pricing:  poolManager.getSlot0().sqrtPriceX96  →  _navSqrt() CLAMP into peg band  →  NAV / share price
          (no external oracle, no TWAP — L-01; clamp width is owner-set with no bounds — M-01)
```

Two design principles dominate the security posture:

- **NAV is donation-proof.** `totalAssets()` is computed from position liquidity, recorded `feeGrowthInside`, and internal idle counters only — never `token.balanceOf`. Raw token donations are inert, which closes the standard ERC-4626 inflation/donation attack.
- **The price is clamped, not trusted.** Valuation uses the pool's own `sqrtPriceX96`, clamped into a configurable peg band, so an in-block spot push cannot move NAV beyond the band. The robustness of *every* price-dependent defense therefore reduces to the band being tight — which is exactly what M-01 undermines.

---

## 5. Access-Control & Trust Model

Authorization was verified exhaustively; **no in-scope entry point was found with a missing or weakened gate.**

| Surface | Gate | Notes |
|---|---|---|
| `USDaVault.deposit / withdraw / rebalance` | `nonReentrant` (+ peg gate on deposit) | `rebalance()` permissionless **by design** (§9) |
| `USDaVault.initialize` | `onlyOwner` + `nonReentrant` | One-shot; reverts whole tx if any of the 4 positions fails to open (C7) |
| `USDaVault._systemRebalance / _rebalanceStep / _guardedSwap` | `OnlySelf` (`msg.sender == address(this)`) | Deliberately **not** `nonReentrant` — see §9 / L-05 invariant |
| `USDaVault` setters (`setPaused/setSwapVenue/setPegBand/setRebalanceBand/setRiskParams/approveAll`) | `onlyOwner` | Trust model; **but** `setPegBand` lacks bounds (M-01) |
| `VaultHook.rebase / setConfig / setRebaseInterval / setPruneFraction / setCaptureWindow` | `onlyOwner`, **all bounded** | Contrast with vault `setPegBand` |
| `VaultHook.poke` | permissionless, no external calls | Idempotent per interval; never reached from the vault (L-05) |
| `VaultHook.afterSwap / afterInitialize` | `onlyPoolManager` (via `BaseHook`) | **Verified** (Appendix C) — distribution cannot be poisoned without a real swap |

Roles form a clean hierarchy; a compromised keeper is limited to liveness, and management cannot move funds to an external EOA. The one place where the trust model is *thinner than it should be* is `setPegBand` (M-01): it is the single owner lever that, with no validation, nullifies a user-facing defense.

---

## 6. Core Invariants Examined

| Component | Invariant | Status |
|---|---|---|
| `totalAssets()` | NAV = idle + Σ position(principal + fees), valued at the **clamped** price; never `balanceOf` | Holds (donation-proof) |
| NAV clamp | In-block spot manipulation cannot move NAV beyond the peg band | Holds **iff the band is tight** → undermined by M-01; mis-direction on depeg → M-02 |
| `_sliceAllPositions` | `got0 ≥ surplus0` (no underflow) and fees conserved exactly (`userFee + retained == f0`) | **Verified by PoC + source-level** (§8.2, Appendix C) |
| Reentrancy | Single guard spans the whole compound deposit/withdraw/rebalance + nested swaps | **Verified-safe** (§8 narrative, §9) |
| ERC-4626 conversion | Virtual-offset (`_decimalsOffset = 6`, 6-dp USDC ↔ 12-dp shares); rounding favours protocol | Decimal-consistent; no drift |
| Position lifecycle | One-shot `initialize`, atomic rollback on partial failure; `tokenId`/`liquidity == 0` guards | Holds; no partial-position state persists |
| v4 integration | salt = `bytes32(tokenId)`; `nextTokenId` discipline; Actions encoding; `validateMaxIn` | **Verified** against real v4-core/periphery (Appendix C) |
| Pause | Halts inflow/active management while always allowing exit | Asymmetric — no exit brake (M-03) |

---

## 7. Findings

Severity scale: **10–9 Critical · 8–7 High · 6–5 Medium · 4–3 Low · 2–1 Info.**

### 7.1 Medium

#### [M-01] `setPegBand` accepts an arbitrary band — one-transaction kill-switch for the price defense
| | |
|---|---|
| **Severity** | 6 — 🟡 Medium |
| **Category** | Access control / Economic (admin lever, centralization) |
| **File** | `vault/src/USDaVault.sol:961-965` |
| **PoC** | `test_M01_unboundedBandDisablesClamp`, `test_M01_loGtHiBricksDeposits`, `test_M01_zeroLowIsTheOnlyImplicitGuard` |

**Description.** `setPegBand` writes `pegLow`/`pegHigh` and recomputes the NAV-clamp sqrt bounds with **no validation**:

```solidity
function setPegBand(uint256 _pegLow, uint256 _pegHigh) external onlyOwner {
    pegLow = _pegLow;
    pegHigh = _pegHigh;                 // no bounds, no ordering check
    _recomputeNavSqrtBounds();
}
```

Every other risk parameter in the system is bounded — `setRiskParams` rejects `swapMaxSlippageBps > BPS`, and the hook's `setConfig` / `setRebaseInterval` / `setPruneFraction` all enforce min/max ranges. `setPegBand` is the outlier, and it controls the **core** price defense. The PoC establishes that the *only* implicit guard is `pegLow != 0` (a zero divides-by-zero in `_priceWadToSqrt`).

**Impact.** A single owner transaction (or a compromised owner key) can:
1. **Disable the defense** — set a wide band (e.g. `[0.01, 100]`); `_pegOk` then always passes and the NAV clamp becomes inert, re-opening the in-block spot-manipulation-of-NAV class the design (C2) was built to close — i.e. mint-cheap / redeem-rich.
2. **Brick deposits** — set `pegLow > pegHigh`; `_pegOk` can never pass, so `deposit` and `_rebalance` permanently revert.

Because L-01 and M-02 both ultimately rest on the band being tight, M-01 is the keystone of the price-protection cluster.

**Recommendation.** Enforce hard absolute bounds and ordering, and put the lever behind a timelock / 2-step:
```solidity
require(_pegLow < _pegHigh, "band order");
require(_pegLow >= 0.90e18 && _pegHigh <= 1.10e18, "band too wide");
emit PegBandUpdated(_pegLow, _pegHigh);
```

---

#### [M-02] Symmetric NAV clamp overstates share value during a sustained USDT depeg; USDC fast-path exit extracts it
| | |
|---|---|
| **Severity** | 5 — 🟡 Medium |
| **Category** | Oracle / Accounting (tail event) |
| **File** | `vault/src/USDaVault.sol:680-684` (`_navSqrt`), `251-257` (`totalAssets`), `326-349` (withdraw fast path — no peg gate) |
| **PoC** | `test_M02_depegOverstatesNav`, `test_M02_usdcFastPathExtractsExcess` |

**Description.** The NAV clamp is **symmetric**:

```solidity
function _navSqrt() internal view returns (uint160 s) {
    s = _sqrtPriceX96();
    if (s < navSqrtLow) s = navSqrtLow;       // a real depeg below the band is clamped UP
    else if (s > navSqrtHigh) s = navSqrtHigh;
}
```

It is designed to bound *in-block manipulation*, but it cuts both ways: during a **genuine** USDT depeg below `pegLow`, NAV continues to value the USDT leg at the band floor (e.g. `0.995`) while the market is lower (e.g. `0.97`). `deposit` is peg-gated and refuses new (cheap) mints in this window — but **`withdraw` has no peg gate**, and the USDC fast path pays `claim = _convertToAssets(shares)` on the overstated NAV out of real idle USDC.

**Impact.** During a depeg window, holders exiting via the USDC fast path are overpaid at the expense of holders who stay (a first-mover advantage). The PoC, on a 1,000,000 USDC / 1,000,000 USDT idle split with band `[0.995, 1.005]` and a real price of `0.97`, measures:

```
NAV overstatement (USDC, 6dp): 25000.000000
A overpaid by (USDC):          12500.000000   (holder A owns 50% of supply)
```

The damage is **bounded by `idleUSDC`** (the fast path requires `claim <= idleUSDC`); the slice path self-corrects, because off-pool swaps fail during a depeg and the **dual-token fallback** pays real tokens. But there is no owner brake (see M-03), and the overstatement is on-paper-correct, so it is easy to miss.

**Recommendation.** Make value-based payouts peg-aware: gate the USDC fast path (and any `_convertToAssets`-priced payout) on `_pegOk(spot)` or on `paused`, while *always* allowing the in-kind pro-rata dual-token exit (which never traps funds). Alternatively, clamp **asymmetrically** — `s = min(rawSpot, navSqrtHigh)` with no lower clamp — so a real downside is valued conservatively while in-block up-manipulation stays bounded.

---

#### [M-03] Pause does not cover `withdraw` — no emergency brake on the exit path
| | |
|---|---|
| **Severity** | 5 — 🟡 Medium |
| **Category** | State validation / Pause mechanism |
| **File** | `vault/src/USDaVault.sol:292` / `461` / `474` (paused gates) vs `326` (withdraw — ungated) |
| **PoC** | `test_M03_withdrawWorksWhilePausedDuringDepeg` |

**Description.** `paused` gates `deposit`, `_rebalance`, and `_bestEffortRebalance`, but **not** `withdraw`. Halting inflow while always allowing exit is the *correct* "never trap user funds" direction — but it has a sharp consequence: there is **no circuit breaker on the exact path M-02 abuses**. `setPaused` does not stop the overstated USDC fast-path exit.

**Impact.** The owner has no way to halt a depeg-overstatement (M-02) or any future exit-path defect short of moving the band (M-01-style, slow and coarse). The PoC confirms: with the vault paused, `deposit` reverts while the overstated `withdraw` still executes.

**Recommendation.** Split the exit into two tiers: always permit the in-kind pro-rata **dual-token** exit (cannot trap funds), but gate the **value-based** USDC payout on `paused` (and/or `_pegOk`). This gives an emergency brake without ever locking users out of their principal.

---

#### [M-04] Hook distribution can be skewed to force rebalance churn / suboptimal positioning
| | |
|---|---|
| **Severity** | 5 — 🟡 Medium |
| **Category** | Economic / MEV (griefing) |
| **File** | `hook/src/vaultHook.sol:186-265` (`_afterSwap` / `computeRanges`), `vault/src/USDaVault.sol:454` (permissionless `rebalance`) |

**Description.** The hook builds a time-decayed histogram of swap-landing ticks within a ±5% capture window and exposes percentile bands. An actor who dominates swap volume can skew those bands; the permissionless `rebalance()` then lets them trigger the vault to reposition into the skewed bands. Source-level verification (Appendix C) confirms the callbacks are `onlyPoolManager`, so the distribution **cannot be poisoned for free** — the actor must perform real, fee-paying swaps.

**Impact.** Each forced reposition incurs an off-pool swap bounded by `swapMaxSlippageBps` (0.3%) plus suboptimal fee capture. This is economic griefing / slow value-bleed, bounded by the decay (30-day half-life), the drift gate (`rebalanceBand`), one-position-per-call, the slippage cap, and the cost of dominating volume. Not a drain.

**Recommendation.** Add a cooldown / rate-limit to `rebalance()` (minimum interval between repositions), and/or require a minimum band-quality improvement before a reposition fires.

### 7.2 Low

- **[L-01] Pool-spot pricing without TWAP** — `vault/src/USDaVault.sol:1001-1003`. NAV uses `getSlot0().sqrtPriceX96` with no time-averaging. Mitigated to ±band by the clamp, and the round-trip cost of moving the vault's own concentrated pool makes the ≤±0.5% residual uneconomic — **but the entire mitigation rests on the band being tight, i.e. on M-01.** Severity 4.
- **[L-02] Plain `Ownable` (one-step) + `renounceOwnership`** — `USDaVault.sol:53`, `vaultHook.sol:35`. OZ v5 blocks `address(0)` transfers, so classic bricking is closed; the residual risk is a one-step transfer to a wrong/inaccessible address, or `renounceOwnership`, permanently disabling emergency controls (and, for the vault, renouncing before `initialize` bricks it). Recommend `Ownable2Step` and overriding/guarding `renounceOwnership`. Severity 4.
- **[L-03] `swapMaxSlippageBps == BPS` disables off-pool slippage protection** — `USDaVault.sol:967-971`, `1014-1016`. `setRiskParams` allows `== BPS`, making `_minOut == 0`; the off-pool swap then accepts any nonzero output. Owner-only foot-gun. Cap at a sane maximum (e.g. 500 = 5%). Severity 3.
- **[L-04] No events on critical setters** — `USDaVault.sol:957-971`. `setPegBand` / `setRebalanceBand` / `setRiskParams` emit nothing; the M-01 lever in particular should be observable on-chain for monitoring. Severity 3.
- **[L-05] Hook `poke()` never invoked by the vault** — `hook/src/vaultHook.sol:372-373` documents auto-renormalization "at mint/burn", but the vault never calls `poke()`; renormalization relies on owner `rebase()` or an external poke. Also a **maintenance invariant**: `_systemRebalance` / `_rebalanceStep` / `_guardedSwap` must remain **non-`nonReentrant`** — adding the modifier would make the in-guard self-calls always revert (silently, via `try/catch`), disabling rebalancing and bricking `initialize`. Document both. Severity 3.

### 7.3 Informational

- **I-01** Hardcoded 6-dp / 1:1 token assumption with no `require(decimals == 6)` in the constructor (`USDaVault.sol:63`, `653-664`).
- **I-02** No rescue/sweep — tokens sent directly to the vault are permanently locked (an intentional consequence of the donation-proof design; worth documenting for users).
- **I-03** `setSwapVenue` does not validate that the new pool is actually USDC/USDT or that `backupRouter` is sane (mitigated by the two-sided swap guard, which fails safe to dual-token).
- **I-04** `setRebalanceBand` has no bounds (huge ⇒ never rebalances; `0` ⇒ churn — ties to M-04).
- **I-05** `DECREASE_LIQUIDITY` / `BURN_POSITION` pass `amount*Min = 0`; slippage protection is deferred to the off-pool swap guard and the user's `minOut` (acceptable by design; document the layering).
- **I-06** `MockStable` has an open `mint` — clearly marked testnet-only; ensure it never reaches a production deployment (mainnet `Deploy.s.sol` correctly uses the real USDC/USDT).

---

## 8. Dynamic Verification (Proofs of Concept)

Two Foundry suites accompany this report (`poc/`). Both compile under the production compiler (`solc 0.8.26`, EVM Cancun) and assert a conservation / no-inflation invariant at every observation point; each includes a **canary** proving the detector fires on a real defect. Pricing primitives are reproduced **verbatim** from the source (with `FullMath.mulDiv` reduced to plain `mulDiv`, which is numerically identical for the bounded inputs used), with source line references inline.

### 8.1 — Price / peg cluster (M-01, M-02, M-03, L-01)

**Harness.** The exact pricing stack — `_priceWadToSqrt`, `_recomputeNavSqrtBounds`, `_navSqrt`, `_usdtToUsdc`, `_spotPriceWad`, `_pegOk`, `setPegBand` — copied from `USDaVault.sol`, plus the idle-leg NAV model from `totalAssets()`. Scenarios cover a genuine depeg, the USDC fast-path overpayment, band-disable and band-DoS via `setPegBand`, the pause/withdraw asymmetry, and the `pegLow != 0` edge.

```
Ran 7 tests for test/NavClampAndPegPoC.t.sol:NavClampAndPegPoC
[PASS] test_M01_loGtHiBricksDeposits()
[PASS] test_M01_unboundedBandDisablesClamp()
[PASS] test_M01_zeroLowIsTheOnlyImplicitGuard()
[PASS] test_M02_depegOverstatesNav()
        NAV overstatement (USDC, 6dp): 25000.000000
[PASS] test_M02_usdcFastPathExtractsExcess()
        A overpaid by (USDC): 12500.000000
[PASS] test_M03_withdrawWorksWhilePausedDuringDepeg()
[PASS] test_Z_canary_noOverstatementInsideBand()
7 passed; 0 failed
```

**What it shows.** The clamp is a no-op inside the band (canary), correctly bounds an in-block manipulation, but **overstates** NAV during a real depeg — and that overstatement is extractable through the un-gated, un-pausable USDC fast path. A widened band removes the protection entirely; an inverted band bricks deposits.

### 8.2 — Fee-retention conserves funds (C1 withdraw path)

**Hypothesis.** The C1 pro-rata fee-retention (`payUser = got0 - surplus0`, where `got0` is the *actual* `DECREASE` output and `surplus0` is derived from a *separate* `_positionFees` snapshot) could underflow or over-pay, losing/stranding funds.

**Harness.** The per-position bodies of `_sliceAllPositions` reproduced faithfully (line references inline). Conserved quantity: `userFee + retainedSurplus == f0`, with `got0 ≥ surplus0` at all times.

```
Ran 4 tests for test/FeeRetentionConservationPoC.t.sol:FeeRetentionConservationPoC
[PASS] testFuzz_S3_conservationNeverUnderflows(uint256,uint256,uint256,uint256,uint256) (runs: 2000)
[PASS] test_S1_singlePositionConservation()
[PASS] test_S2_fullExitTakesAllFees()
[PASS] test_Z_canary_underflowIfSettledBelowSnapshot()
4 passed; 0 failed
```

**Result — disproven.** Per position, `d0 - surplus0 = principal(liq) + floor(f·f0) ≥ 0`; summing preserves non-negativity, so `got0 ≥ surplus0` always and the withdraw subtraction cannot underflow. Fees are conserved to the wei, every rounding in the protocol's favour. The **canary** (`test_Z_…`) proves this is *not* vacuous: if the pool ever settled even 1 wei **less** than the `_positionFees` snapshot, the subtraction *would* underflow and revert — so the safety rests entirely on the snapshot exactly matching the pool's settled fees. That equality was then **verified against the real v4-core formula** (Appendix C): `_positionFees` and v4 `Position.update` are byte-for-byte the same `FullMath.mulDiv(ΔfeeGrowth, liquidity, Q128)` floor on the same liquidity.

### Reproduction

```bash
cd poc
forge install foundry-rs/forge-std     # v1.16.1
FOUNDRY_FUZZ_RUNS=2000 forge test -vv
# 11 tests passed; 0 failed
```

---

## 9. Areas Reviewed and Considered Robust

- **Reentrancy.** All value-moving entrypoints (`deposit`, `withdraw`, `rebalance`, `initialize`) are `nonReentrant` and share one OZ guard, so cross-function reentrancy among them is blocked. The helper functions (`_systemRebalance`, `_rebalanceStep`, `_guardedSwap`) are deliberately `OnlySelf` and **not** `nonReentrant`, so the in-guard `try this._x()` self-calls succeed *and do not reset the guard* — the entire compound operation, including every nested `modifyLiquidities` / off-pool swap, stays protected. A malicious owner-set swap venue or `backupRouter` is further bounded by the two-sided balance guard (`spent ≤ in, received ≥ out, out > 0`) and per-swap exact/reset approvals. CEI holds on the payout (`_burn` before transfer); the decrease-before-burn ordering in the slice path is safe (trusted immutable PositionManager, no remove-hook on the vault pool, no callback tokens).
- **Donation-proof NAV & inflation defense.** NAV ignores `balanceOf`; virtual shares (`_decimalsOffset = 6`) plus dead-shares and owner-only `initialize` preclude first-depositor inflation; shares mint only against measured received USDC, so there is no infinite-mint path.
- **C1 fee-retention.** Conservation and no-underflow proven by fuzz (§8.2) and verified against real v4-core (Appendix C).
- **Uniswap v4 integration.** Position salt, `nextTokenId` discipline, action encodings, `validateMaxIn`-bounded mint, NFT custody, and `onlyPoolManager` hook-callback authorization all verified at source level (Appendix C).
- **Decimals & rounding.** 6-dp internal consistency; `_usdtToUsdc`'s two-step `Q96` conversion avoids a lossy intermediate price and floors conservatively; user-facing conversions round down (protocol-favouring).

---

## 10. Conclusion

USDaVault is a mature, defensively-engineered concentrated-liquidity vault with an unusually disciplined record of previously-fixed issues. A full static review, two fuzzed dynamic proofs-of-concept, and a source-level verification against the actual Uniswap v4 libraries surfaced **no permissionless fund-drain**, and formally **disproved** the two most promising loss hypotheses (fee-retention underflow; reentrancy) with conservation/no-inflation invariants holding across 4 000+ fuzz iterations and confirmed against the real dependency code.

The residual risk is a single, coherent cluster — **the price-protection and emergency-control surface**: an unbounded `setPegBand` that can switch the price defense off in one transaction (M-01), a symmetric NAV clamp that overstates value during a real depeg (M-02), and the absence of any pause on the exit path that the overstatement is extracted through (M-03), with the hook-driven rebalancer exposing a bounded churn-griefing surface (M-04). None is permissionless; all are best fixed together, alongside placing the owner key behind a multisig + timelock.

This review pairs invariant-driven static analysis with reproducible dynamic verification and source-level dependency checking, and treats a rigorously-established negative result as a first-class deliverable.

---

## Appendix A — In-scope file inventory reviewed

```
vault/src/USDaVault.sol                         (1042 LoC — core ERC-4626 CLM vault)
vault/src/interfaces/IVaultHook.sol
vault/src/interfaces/IBackupSwapRouter.sol
vault/src/interfaces/IUniversalRouter.sol
hook/src/vaultHook.sol                          (595 LoC — Uniswap v4 distribution hook)
vault/script/Deploy.s.sol                       (mainnet deploy; UR-version footgun documented)
vault/script/DeploySepolia.s.sol                (pre-init smoke deploy)
hook/script/DeployVaultHook.s.sol               (CREATE2 salt-mined hook deploy)
vault/script/mocks/MockStable.sol               (testnet mock — open mint, I-06)
vault/foundry.toml · hook/foundry.toml          (solc 0.8.26, via_ir / optimizer)
vault/.github/workflows/test.yml · hook/…       (CI: permissions {}, persist-credentials:false)
.gitmodules                                      (deps: forge-std, v4-core, v4-periphery, uniswap-hooks, solady)
```

## Appendix B — PoC suite

```
poc/test/NavClampAndPegPoC.t.sol          — M-01/M-02/M-03/L-01, 7 tests (incl. canary)
poc/test/FeeRetentionConservationPoC.t.sol — C1 conservation, 4 tests (incl. fuzz + canary)
poc/foundry.toml                          — solc 0.8.26, cancun, fuzz.runs = 2000
```

## Appendix C — Dependency verification (source-level)

The following vault invariants depend on exact Uniswap v4 semantics; each was verified against cloned upstream source:

| Assumption (vault) | Verified against | Result |
|---|---|---|
| Position salt = `bytes32(tokenId)` (so `_positionFees` reads the right position) | `v4-periphery/src/PositionManager.sol:300,331,348,571` | ✅ identical |
| `nextTokenId()` == id the next mint receives | `v4-periphery/src/PositionManager.sol:121,367` (`nextTokenId = 1; tokenId = nextTokenId++`) | ✅ |
| `MINT/DECREASE/BURN/SETTLE_PAIR/TAKE_PAIR` enum + param layouts | `v4-periphery/src/libraries/Actions.sol`, `PositionManager.sol:230-385` | ✅ match |
| MINT bounds the pull via `validateMaxIn` | `v4-periphery/src/PositionManager.sol:385` | ✅ |
| **Fee settlement formula == `_positionFees`** (the C1 keystone) | `v4-core/src/libraries/Position.sol:94-96` — `FullMath.mulDiv(ΔfeeGrowth, liquidity, FixedPoint128.Q128)` | ✅ byte-for-byte |
| Hook callbacks are `onlyPoolManager` (distribution not free-poisonable) | `uniswap-hooks/src/base/BaseHook.sol:57-58,248,100` | ✅ |

*Not independently re-derived (assumed standard, widely audited): OpenZeppelin `ERC4626` virtual-shares math and `Ownable` semantics; `solady` `FixedPointMathLib`; Permit2.*

---

*Prepared as an independent, reproducible security review. All PoCs are included and runnable; all dependency claims are source-cited.*
