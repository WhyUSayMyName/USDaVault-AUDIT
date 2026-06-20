// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

/**
 * @title NavClampAndPegPoC
 * @notice Logic-faithful proof-of-concept for the USDaVault price / peg-clamp cluster.
 *
 *         The pricing primitives below are copied VERBATIM (reduced to plain `mulDiv` because all
 *         magnitudes used here stay < 2^256, which is numerically identical to v4-core `FullMath`
 *         for these inputs) from `vault/src/USDaVault.sol`:
 *
 *           - _priceWadToSqrt       (USDaVault.sol:695-700)
 *           - _recomputeNavSqrtBounds (USDaVault.sol:687-691)
 *           - _navSqrt              (USDaVault.sol:680-684)   <-- the symmetric clamp
 *           - _usdtToUsdc          (USDaVault.sol:653-664)
 *           - _spotPriceWad / _pegOk (USDaVault.sol:668-676)
 *
 *         NAV is modelled as the contract computes it for the idle legs
 *         (`totalAssets()` USDaVault.sol:251-257): idleUSDC + usdtToUsdc(idleUSDT, navSqrt).
 *         Positions are omitted from the model; they add USDC- and USDT-leg value that is clamped
 *         by the SAME `_navSqrt`, so the conclusions scale to the full NAV.
 *
 *         Demonstrates:
 *           M-02  Depeg overstatement: a real USDT depeg below the band makes NAV value USDT at the
 *                 band floor, overstating share value; a USDC fast-path exiter extracts > fair.
 *           M-01  Unbounded `setPegBand` disables the clamp + peg gate (rug lever) and can DoS deposits.
 *           M-03  Pause does not cover withdraw -> no emergency brake on the M-02 exit.
 *           L-01  Pricing is pool-spot; safety rests entirely on a TIGHT band (i.e. on M-01).
 */
contract NavClampAndPegPoC is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant Q96 = 79228162514264337593543950336; // 2**96
    bool internal constant USDC_IS_TOKEN0 = true; // fix one orientation for the PoC

    // ----- band state (mirrors the contract's storage) -----
    uint256 internal pegLow;
    uint256 internal pegHigh;
    uint160 internal navSqrtLow;
    uint160 internal navSqrtHigh;

    function setUp() public {
        // Default band from the constructor (USDaVault.sol:228-229).
        _setPegBand(0.995e18, 1.005e18);
    }

    // ============================================================
    //  Verbatim pricing primitives
    // ============================================================

    /// @dev USDaVault.sol:695-700  (usdcIsToken0 branch)
    function _priceWadToSqrt(uint256 priceWad) internal pure returns (uint160) {
        uint256 ratio = USDC_IS_TOKEN0
            ? mulDiv(WAD, uint256(1) << 192, priceWad)
            : mulDiv(priceWad, uint256(1) << 192, WAD);
        return uint160(sqrt(ratio));
    }

    /// @dev USDaVault.sol:687-691
    function _recomputeNavSqrtBounds() internal {
        uint160 a = _priceWadToSqrt(pegLow);
        uint160 b = _priceWadToSqrt(pegHigh);
        (navSqrtLow, navSqrtHigh) = a < b ? (a, b) : (b, a);
    }

    /// @dev USDaVault.sol:680-684 — the SYMMETRIC clamp at the heart of M-02.
    function _navSqrt(uint160 spot) internal view returns (uint160 s) {
        s = spot;
        if (s < navSqrtLow) s = navSqrtLow;
        else if (s > navSqrtHigh) s = navSqrtHigh;
    }

    /// @dev USDaVault.sol:653-664 (usdcIsToken0 branch)
    function _usdtToUsdc(uint256 usdtAmt, uint160 sqrtP) internal pure returns (uint256) {
        if (usdtAmt == 0) return 0;
        if (USDC_IS_TOKEN0) {
            uint256 t = mulDiv(usdtAmt, Q96, sqrtP);
            return mulDiv(t, Q96, sqrtP);
        } else {
            uint256 t = mulDiv(usdtAmt, sqrtP, Q96);
            return mulDiv(t, sqrtP, Q96);
        }
    }

    /// @dev USDaVault.sol:668-676
    function _spotPriceWad(uint160 sqrtP) internal pure returns (uint256) {
        require(sqrtP != 0, "NotInitialized");
        return _usdtToUsdc(WAD, sqrtP);
    }

    function _pegOk(uint160 sqrtP) internal view returns (bool) {
        uint256 p = _spotPriceWad(sqrtP);
        return p >= pegLow && p <= pegHigh;
    }

    /// @dev USDaVault.sol:961-965 — note: NO bounds validation (this is M-01).
    function _setPegBand(uint256 _lo, uint256 _hi) internal {
        pegLow = _lo;
        pegHigh = _hi;
        _recomputeNavSqrtBounds();
    }

    // NAV of the idle legs as the contract computes it (totalAssets, USDaVault.sol:251-257).
    function _navIdle(uint256 idleUSDC, uint256 idleUSDT, uint160 spot) internal view returns (uint256) {
        return idleUSDC + _usdtToUsdc(idleUSDT, _navSqrt(spot));
    }

    // ============================================================
    //  M-02 — Depeg overstatement
    // ============================================================

    /// @notice A real USDT depeg below the band floor makes NAV value the USDT leg at the floor
    ///         (0.995), not the market (0.97). NAV is overstated.
    function test_M02_depegOverstatesNav() public {
        uint256 idleUSDC = 1_000_000e6; // 1M USDC (6dp)
        uint256 idleUSDT = 1_000_000e6; // 1M USDT held outside positions

        uint160 realSpot = _priceWadToSqrt(0.97e18); // USDT trading at 0.97 USDC — genuine depeg
        assertFalse(_pegOk(realSpot), "depeg should fail the peg gate");

        uint256 navClamped = _navIdle(idleUSDC, idleUSDT, realSpot); // what the vault reports
        uint256 navReal = idleUSDC + _usdtToUsdc(idleUSDT, realSpot); // economic reality

        assertGt(navClamped, navReal, "M-02: clamped NAV must overstate vs market during depeg");

        // Overstatement is ~ idleUSDT * (0.995 - 0.97) = ~25k USDC on a 1M USDT leg.
        uint256 overstatement = navClamped - navReal;
        assertApproxEqRel(overstatement, 25_000e6, 0.02e18); // within 2%
        emit log_named_decimal_uint("NAV overstatement (USDC, 6dp)", overstatement, 6);
    }

    /// @notice The overstatement is extractable: a USDC fast-path exiter is paid on the overstated
    ///         NAV from real idle USDC, diluting holders who stay. (withdraw fast path,
    ///         USDaVault.sol:339-349 — note `withdraw` has NO peg gate, USDaVault.sol:326.)
    function test_M02_usdcFastPathExtractsExcess() public {
        uint256 idleUSDC = 1_000_000e6;
        uint256 idleUSDT = 1_000_000e6;
        uint256 supply = 2_000_000e18; // 12-dp shares; holder A and B own half each
        uint256 sharesA = 1_000_000e18;

        uint160 realSpot = _priceWadToSqrt(0.97e18);

        // Vault prices the claim off the (overstated) clamped NAV.
        uint256 navClamped = _navIdle(idleUSDC, idleUSDT, realSpot);
        uint256 navReal = idleUSDC + _usdtToUsdc(idleUSDT, realSpot);

        uint256 claimPaid = mulDiv(sharesA, navClamped, supply); // USDC paid out of idle (fast path)
        uint256 claimFair = mulDiv(sharesA, navReal, supply); // what A is economically entitled to

        assertGt(claimPaid, claimFair, "M-02: exiter is overpaid at the expense of stayers");
        assertLe(claimPaid, idleUSDC, "fast path requires claim <= idleUSDC");

        emit log_named_decimal_uint("A overpaid by (USDC)", claimPaid - claimFair, 6);

        // Remaining holder B is left strictly worse off (dilution).
        uint256 navAfterReal = navReal - claimFair > 0 ? (idleUSDC - claimPaid) + _usdtToUsdc(idleUSDT, realSpot) : 0;
        uint256 bBackingAfter = mulDiv(supply - sharesA, navAfterReal, supply - sharesA); // == navAfterReal
        uint256 bBackingFair = navReal - claimFair; // if A had taken only fair value
        assertLt(bBackingAfter, bBackingFair, "M-02: stayers diluted by the overpayment");
    }

    // ============================================================
    //  M-01 — Unbounded setPegBand disables protection
    // ============================================================

    /// @notice setPegBand(wide, nonzero) makes the peg gate always pass and the NAV clamp inert, so
    ///         spot manipulation moves NAV freely again (re-opens the C2 attack class). Any nonzero
    ///         band is accepted — there is no width cap.
    function test_M01_unboundedBandDisablesClamp() public {
        // sanity: with the tight default band, an extreme spot is clamped to the floor.
        uint160 extreme = _priceWadToSqrt(0.50e18); // 0.50 — wild manipulation
        uint256 navTight = _usdtToUsdc(1_000_000e6, _navSqrt(extreme));
        assertApproxEqRel(navTight, 995_000e6, 0.02e18); // clamped to ~0.995 floor

        // owner widens the band with no validation (1 cent .. 100x). Accepted unconditionally.
        _setPegBand(0.01e18, 100e18);

        assertTrue(_pegOk(extreme), "M-01: wide band makes the peg gate always pass");
        uint256 navWide = _usdtToUsdc(1_000_000e6, _navSqrt(extreme));
        assertApproxEqRel(navWide, 500_000e6, 0.02e18); // clamp gone -> NAV tracks the manipulated spot
        assertLt(navWide, navTight, "M-01: protection removed -> NAV now follows manipulated spot");
    }

    /// @notice The ONLY implicit bound on `setPegBand` is that pegLow != 0 (a zero divides-by-zero in
    ///         `_priceWadToSqrt`). Everything else — width, ordering sanity vs. economic meaning — is
    ///         unchecked. Documents the precise edge of the missing validation.
    function test_M01_zeroLowIsTheOnlyImplicitGuard() public {
        vm.expectRevert(); // div-by-zero in _priceWadToSqrt(0)
        this.setPegBandExternal(0, 1.005e18);
        // ...but a near-zero floor sails through:
        this.setPegBandExternal(1, 100e18);
    }

    function setPegBandExternal(uint256 lo, uint256 hi) external {
        _setPegBand(lo, hi);
    }

    /// @notice setPegBand with lo > hi bricks deposits (the peg gate can never pass).
    function test_M01_loGtHiBricksDeposits() public {
        _setPegBand(1.01e18, 0.99e18); // inverted, no validation rejects it
        uint160 atPeg = _priceWadToSqrt(1.0e18);
        assertFalse(_pegOk(atPeg), "M-01: inverted band => deposit peg gate always reverts (DoS)");
    }

    // ============================================================
    //  M-03 — Pause does not gate withdraw (modelled)
    // ============================================================

    bool internal paused;

    function _deposit() internal view {
        // USDaVault.sol:292 — deposit reverts when paused.
        require(!paused, "IsPaused");
    }

    function _withdrawFastPath(uint256 idleUSDC, uint256 idleUSDT, uint256 shares, uint256 supply, uint160 spot)
        internal
        view
        returns (uint256)
    {
        // USDaVault.sol:326-349 — withdraw has NO `paused` check and NO peg gate.
        return mulDiv(shares, _navIdle(idleUSDC, idleUSDT, spot), supply);
    }

    /// @notice Even paused, the overstated USDC fast-path withdraw still executes — the owner has no
    ///         emergency brake on the exact path M-02 abuses.
    function test_M03_withdrawWorksWhilePausedDuringDepeg() public {
        paused = true;

        // deposits are halted...
        vm.expectRevert(bytes("IsPaused"));
        this.depositExternal();

        // ...but the overstated withdraw is not.
        uint160 realSpot = _priceWadToSqrt(0.97e18);
        uint256 paid = _withdrawFastPath(1_000_000e6, 1_000_000e6, 1_000_000e18, 2_000_000e18, realSpot);
        uint256 fair = mulDiv(1_000_000e18, 1_000_000e6 + _usdtToUsdc(1_000_000e6, realSpot), 2_000_000e18);
        assertGt(paid, fair, "M-03: paused does not stop the overstated exit");
    }

    function depositExternal() external view {
        _deposit();
    }

    // ============================================================
    //  Canary — the detector fires on a real defect
    // ============================================================

    /// @notice With the price inside the band (no depeg), there is NO overstatement. Proves the
    ///         M-02 assertions are meaningful and not always-true.
    function test_Z_canary_noOverstatementInsideBand() public view {
        uint160 spot = _priceWadToSqrt(1.0e18); // exactly at peg, inside the band
        uint256 navClamped = _navIdle(1_000_000e6, 1_000_000e6, spot);
        uint256 navReal = 1_000_000e6 + _usdtToUsdc(1_000_000e6, spot);
        assertEq(navClamped, navReal, "canary: inside the band, clamp must be a no-op");
    }

    // ============================================================
    //  Math (numerically identical to FullMath/Math.sqrt for these inputs)
    // ============================================================

    function mulDiv(uint256 a, uint256 b, uint256 d) internal pure returns (uint256) {
        return (a * b) / d; // safe: all products used here are < 2**256
    }

    function sqrt(uint256 x) internal pure returns (uint256 z) {
        if (x == 0) return 0;
        z = (x + 1) / 2;
        uint256 y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
        return y;
    }
}
