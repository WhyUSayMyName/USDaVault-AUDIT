# Remediation Roadmap — USDaVault

Prioritised fixes for the findings in [`USDaVault-Security-Review.md`](./USDaVault-Security-Review.md). The four Medium findings are one cluster (price protection + emergency control) and are best fixed together, alongside placing the owner key behind a **multisig + timelock**.

| Priority | ID | Sev | Effort | Action |
|---|---|---|---|---|
| 1 | M-01 | 6 | XS | Bound `setPegBand`; emit an event; timelock the lever |
| 2 | M-02 | 5 | S | Peg-gate value-based payouts, or clamp NAV asymmetrically |
| 3 | M-03 | 5 | S | Add a withdraw circuit breaker that still allows in-kind exit |
| 4 | M-04 | 5 | S | Cooldown / min-improvement gate on `rebalance()` |
| 5 | L-02 | 4 | XS | `Ownable2Step` + guard `renounceOwnership` |
| 6 | L-03 | 3 | XS | Cap `swapMaxSlippageBps` |
| 7 | L-04 | 3 | XS | Events on all parameter setters |
| 8 | L-05 | 3 | XS | Call `poke()` in `_rebalance` (or fix docs) + keep self-call helpers non-`nonReentrant` |
| 9 | I-01…I-06 | 2 | XS | Hardening (see report §7.3) |

---

## M-01 — bound `setPegBand`

`vault/src/USDaVault.sol:961-965`

```solidity
event PegBandUpdated(uint256 pegLow, uint256 pegHigh);

function setPegBand(uint256 _pegLow, uint256 _pegHigh) external onlyOwner {
    require(_pegLow < _pegHigh, "peg: order");
    require(_pegLow >= 0.90e18 && _pegHigh <= 1.10e18, "peg: too wide"); // hard absolute bounds
    // optional: require minimum width so the band can't be collapsed to a point
    pegLow = _pegLow;
    pegHigh = _pegHigh;
    _recomputeNavSqrtBounds();
    emit PegBandUpdated(_pegLow, _pegHigh);
}
```

Place this setter (and `setSwapVenue`) behind a timelock so a band change is observable before it takes effect.

## M-02 — stop the depeg overstatement leaking through withdraw

Two viable approaches; pick one.

**(a) Asymmetric clamp** — value real downside conservatively, keep up-manipulation bounded. `vault/src/USDaVault.sol:680-684`:

```solidity
function _navSqrt() internal view returns (uint160 s) {
    s = _sqrtPriceX96();
    // clamp only the UPSIDE (anti-manipulation); let a genuine depeg flow through downward.
    if (s > navSqrtHigh) s = navSqrtHigh;
    // NOTE: for the token0/token1 orientation, "depeg = USDT cheaper" maps to one sqrt direction;
    // apply the one-sided clamp on the side that corresponds to over-valuing the USDT leg.
}
```

**(b) Peg-gate the value-based exit** — keep the symmetric clamp but refuse value-priced payouts off-peg, while always allowing in-kind exit (this also delivers M-03). In `withdraw` (`USDaVault.sol:326-360`):

```solidity
bool offPeg = !_pegOk(_sqrtPriceX96());
// fast path: only when on peg
if (wantToken == address(USDC) && !offPeg) {
    uint256 claim = _convertToAssets(shares, Math.Rounding.Floor);
    if (claim <= idleUSDC) { /* ... unchanged ... */ }
}
// off-peg: force the in-kind, value-conserving dual-token slice path (never traps funds)
```

## M-03 — withdraw circuit breaker (pairs with M-02b)

Introduce a dedicated flag so the owner can halt *value-based* exits during an incident without locking principal:

```solidity
bool public exitValueFrozen; // set by owner in an emergency

function setExitValueFrozen(bool f) external onlyOwner { exitValueFrozen = f; emit ExitValueFrozen(f); }

// in withdraw: if (exitValueFrozen || !_pegOk(spot)) -> route to in-kind dual-token only
```

In-kind pro-rata dual-token redemption stays available at all times (funds are never trapped); only the NAV-priced USDC fast path is gated.

## M-04 — rate-limit `rebalance()`

`vault/src/USDaVault.sol:454`

```solidity
uint256 public lastRebalanceAt;
uint256 public rebalanceCooldown; // owner-set, bounded

function rebalance() external nonReentrant {
    if (!initialized) revert NotInitialized();
    require(block.timestamp >= lastRebalanceAt + rebalanceCooldown, "cooldown");
    lastRebalanceAt = block.timestamp;
    _rebalance();
}
```

Optionally require the new hook bands to be a minimum improvement over the current ranges before repositioning.

## L-02 — two-step ownership

```solidity
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
contract USDaVault is ERC4626, Ownable2Step, ReentrancyGuard { ... }

// and disable accidental renounce:
function renounceOwnership() public view override onlyOwner { revert("disabled"); }
```

Apply the same to `VaultHook`.

## L-03 — cap slippage parameter

`vault/src/USDaVault.sol:967-971`

```solidity
function setRiskParams(uint16 _swapMaxSlippageBps, uint256 _rebalanceGasCap) external onlyOwner {
    require(_swapMaxSlippageBps <= 500, "slippage: too high"); // 5% hard cap, not BPS
    swapMaxSlippageBps = _swapMaxSlippageBps;
    rebalanceGasCap = _rebalanceGasCap;
}
```

## L-04 — events on setters

Emit a typed event from `setPegBand` (M-01), `setRebalanceBand`, and `setRiskParams`.

## L-05 — hook maintenance

- Call `IVaultHook(hook).poke(POOL_ID)` at the top of `_rebalance` (or remove the "vault calls poke" claim from the hook docs).
- Add a comment above `_systemRebalance` / `_rebalanceStep` / `_guardedSwap`:
  `// INVARIANT: must NOT be nonReentrant — relies on OnlySelf + the outer guard; adding it silently breaks rebalancing.`

## Informational (I-01 … I-06)

- `require(IERC20Metadata(address(_usdc)).decimals() == 6 && ...)` in the constructor.
- Document that direct token donations are permanently locked by design (no rescue).
- Validate the swap pool's currencies in `setSwapVenue`.
- Bound `setRebalanceBand`.
- Document the `amount*Min = 0` slippage layering on DECREASE/BURN.
- Keep `MockStable` out of any production deployment path.
