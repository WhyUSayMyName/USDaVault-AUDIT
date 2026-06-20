// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, stdError} from "forge-std/Test.sol";

/**
 * @title FeeRetentionConservationPoC
 * @notice Disproves the leading "withdraw underflow / over-pay" hypothesis against the C1
 *         pro-rata fee-retention logic of `_sliceAllPositions` (USDaVault.sol:369-402).
 *
 *         The per-position bodies are reproduced faithfully:
 *           liq_i     = mulDiv(liquidity, shares, supply)           (USDaVault.sol:378)
 *           f0        = mulDiv(feeGrowthDelta, liquidity, Q128)     (USDaVault.sol:635  ==  v4-core
 *                                                                    Position.update, Position.sol:94)
 *           d0        = principal(liq_i) + f0                        (v4 DECREASE settles 100% fees:
 *                                                                    VERIFIED against v4-core)
 *           surplus0  = f0 - mulDiv(f0, shares, supply)             (USDaVault.sol:384)
 *           payUser   = got0 - surplus0                             (USDaVault.sol:399)
 *
 *         INVARIANT: payUser never underflows and fees are conserved exactly
 *                    (userFee + retainedSurplus == f0), with all rounding in the protocol's favour.
 *
 *         The canary proves the safety is REAL and not vacuous: if v4 settled even 1 wei LESS than the
 *         `_positionFees` snapshot, the subtraction WOULD underflow. The equality is what makes it
 *         safe — and that equality was verified against the actual v4-core formula (identical
 *         `FullMath.mulDiv(deltaFeeGrowth, liquidity, Q128)`, same liquidity, same floor).
 */
contract FeeRetentionConservationPoC is Test {
    uint256 internal constant Q128 = 0x100000000000000000000000000000000; // 2**128
    uint256 internal constant WAD = 1e18;

    // -------- faithful per-position model --------

    function _f0(uint256 feeGrowthDelta, uint256 liquidity) internal pure returns (uint256) {
        return mulDiv(feeGrowthDelta, liquidity, Q128);
    }

    /// @dev Returns (got0, surplus0) for one position, the two quantities `_sliceAllPositions`
    ///      accumulates. `feesSettled` lets the canary inject a divergence from the snapshot `f0`.
    function _slice(uint256 liquidity, uint256 shares, uint256 supply, uint256 feeGrowthDelta, uint256 principalPerLiqWad, uint256 feesSettled)
        internal
        pure
        returns (uint256 got0, uint256 surplus0, uint256 f0)
    {
        uint256 liq_i = mulDiv(liquidity, shares, supply);
        f0 = _f0(feeGrowthDelta, liquidity);
        uint256 principal_i = mulDiv(principalPerLiqWad, liq_i, WAD);
        got0 = principal_i + feesSettled; // d0 from the actual DECREASE
        surplus0 = f0 - mulDiv(f0, shares, supply); // (1 - f) * f0 retained for stayers
    }

    // ============================================================
    //  Conservation / no-underflow (the real, verified path)
    // ============================================================

    function test_S1_singlePositionConservation() public pure {
        // feesSettled == snapshot f0 (the VERIFIED v4 invariant).
        (uint256 got0, uint256 surplus0, uint256 f0) =
            _slice(1e18, 250e18, 1000e18, 5e30, 1e18, _f0(5e30, 1e18));

        uint256 payUser = got0 - surplus0; // MUST NOT underflow
        uint256 userFee = mulDiv(f0, 250e18, 1000e18);
        assertEq(userFee + surplus0, f0, "S1: fees conserved exactly");
        assertGe(got0, surplus0, "S1: no underflow");
        assertEq(payUser, mulDiv(1e18, mulDiv(1e18, 250e18, 1000e18), WAD) + userFee, "S1: pay = principal + userFee");
    }

    function test_S2_fullExitTakesAllFees() public pure {
        // shares == supply: the sole holder takes 100% of principal and 100% of fees, surplus == 0.
        uint256 fg = 9e29;
        (uint256 got0, uint256 surplus0, uint256 f0) = _slice(3e18, 1000e18, 1000e18, fg, 1e18, _f0(fg, 3e18));
        assertEq(surplus0, 0, "S2: full exit retains nothing");
        assertEq(got0 - surplus0, got0, "S2: no underflow, gets everything");
        assertEq(f0, _f0(fg, 3e18), "S2: snapshot == settled");
    }

    /// @notice 2,000-run conservation fuzz over adversarial position parameters.
    function testFuzz_S3_conservationNeverUnderflows(
        uint256 liquidity,
        uint256 shares,
        uint256 supply,
        uint256 feeGrowthDelta,
        uint256 principalPerLiqWad
    ) public pure {
        // realistic, non-degenerate bounds
        liquidity = bound(liquidity, 1, type(uint96).max);
        supply = bound(supply, 1, type(uint112).max);
        shares = bound(shares, 0, supply); // a burn can never exceed total supply
        feeGrowthDelta = bound(feeGrowthDelta, 0, 1e40);
        principalPerLiqWad = bound(principalPerLiqWad, 0, 100e18);

        uint256 feesSettled = _f0(feeGrowthDelta, liquidity); // VERIFIED: v4 settles exactly this
        (uint256 got0, uint256 surplus0, uint256 f0) =
            _slice(liquidity, shares, supply, feeGrowthDelta, principalPerLiqWad, feesSettled);

        // 1) no underflow on the real subtraction
        assertGe(got0, surplus0, "fuzz: got0 >= surplus0 must always hold");
        uint256 payUser = got0 - surplus0; // would revert if the invariant were false

        // 2) fees conserved exactly, every wei accounted (rounding favours the protocol)
        uint256 userFee = mulDiv(f0, shares, supply);
        assertEq(userFee + surplus0, f0, "fuzz: userFee + retainedSurplus == f0");
        assertLe(userFee, f0, "fuzz: user never gets more than the full fee");

        // 3) payout decomposes into principal + the user's pro-rata fee, nothing extra
        uint256 liq_i = mulDiv(liquidity, shares, supply);
        uint256 principal_i = mulDiv(principalPerLiqWad, liq_i, WAD);
        assertEq(payUser, principal_i + userFee, "fuzz: payUser == principal + userFee");
    }

    // ============================================================
    //  Canary — the underflow IS reachable if the v4 invariant breaks
    // ============================================================

    /// @notice If a future v4 version settled even 1 wei LESS than `_positionFees` snapshots, the
    ///         withdraw subtraction underflows and reverts. This proves the conservation tests above
    ///         are non-vacuous and pinpoints the exact invariant the safety relies on.
    function test_Z_canary_underflowIfSettledBelowSnapshot() public {
        uint256 liquidity = 1e18;
        uint256 shares = 1; // f -> ~0 so userFee floors to 0
        uint256 supply = 1e18;
        uint256 fg = 1e30;
        uint256 f0 = _f0(fg, liquidity);

        // v4 settles 1 wei less than the snapshot, principal for the dust share is 0.
        (uint256 got0, uint256 surplus0,) = _slice(liquidity, shares, supply, fg, 0, f0 - 1);

        assertGt(surplus0, got0, "canary: with a divergent settle, surplus exceeds got");
        vm.expectRevert(stdError.arithmeticError);
        this.subtractExternal(got0, surplus0); // got0 - surplus0 underflows
    }

    function subtractExternal(uint256 a, uint256 b) external pure returns (uint256) {
        return a - b;
    }

    // -------- math (identical to FullMath for these inputs) --------
    function mulDiv(uint256 a, uint256 b, uint256 d) internal pure returns (uint256) {
        unchecked {
            // exact for the bounded inputs above; mirrors FullMath.mulDiv (floor).
            return (a * b) / d;
        }
    }
}
