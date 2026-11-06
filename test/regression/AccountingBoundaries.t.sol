// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test, stdError} from "forge-std/Test.sol";
import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {AccountingLib} from "../../contracts/tranches/utils/AccountingLib.sol";
import {AccountingStorage} from "../../contracts/tranches/accounting/AccountingStorage.sol";

contract PackedProjectionBoundaryHarness {
    AccountingStorage.BoughtProjection public bought;

    function set(int256 net, uint256 losses) external {
        bought.net = AccountingLib.toInt128(net);
        bought.losses = AccountingLib.toUint128(losses);
    }

    function allocate(int256 pnl, uint256 factor, uint256 seniorTime, uint256 totalTime)
        external pure returns (int256)
    {
        return AccountingLib.proportionalPnL(pnl, factor, seniorTime, totalTime);
    }
}

/// @notice ACC-03: explicit packed bounds and signed rounding, independently of stateful accounting.
contract AccountingMathBoundariesTest is Test {
    PackedProjectionBoundaryHarness internal h = new PackedProjectionBoundaryHarness();

    function test_packedTrackerLimitsAndAtomicOverflow() public {
        h.set(type(int128).min, type(uint128).max);
        (int128 net, uint128 losses) = h.bought();
        assertEq(net, type(int128).min);
        assertEq(losses, type(uint128).max);
        h.set(type(int128).max, 0);
        (net, losses) = h.bought();
        assertEq(net, type(int128).max);
        assertEq(losses, 0);
        vm.expectRevert(AccountingLib.CastOverflow.selector);
        h.set(int256(type(int128).max) + 1, 0);
        vm.expectRevert(AccountingLib.CastOverflow.selector);
        h.set(int256(type(int128).min) - 1, 0);
        vm.expectRevert(AccountingLib.CastOverflow.selector);
        h.set(123, uint256(type(uint128).max) + 1);
        (net, losses) = h.bought();
        assertEq(net, type(int128).max, "failed second cast rolls back first packed write");
        assertEq(losses, 0);
        h.set(0, 0);
        (net, losses) = h.bought();
        assertEq(net, 0);
        assertEq(losses, 0);
    }

    function test_roundingTowardZeroAndZeroNumerators() public view {
        assertEq(h.allocate(7, 0.5e18, 1, 3), 1);
        assertEq(h.allocate(-7, 0.5e18, 1, 3), -1);
        assertEq(h.allocate(1, 0.5e18, 1, 3), 0);
        assertEq(h.allocate(-1, 0.5e18, 1, 3), 0);
        assertEq(h.allocate(0, 1e18, 1, 1), 0);
        assertEq(h.allocate(1, 0, 1, 1), 0);
        assertEq(h.allocate(1, 1e18, 0, 1), 0);
    }

    function test_fullPrecisionIntermediateProduct() public view {
        int256 pnl = int256((uint256(1) << 180) + 1);
        // pnl * factor * seniorTime exceeds uint256; the final result fits.
        assertEq(h.allocate(pnl, 0.5e18, 1e24, 1e24), pnl / 2);
        assertEq(h.allocate(-pnl, 0.5e18, 1e24, 1e24), -pnl / 2);
    }

    function test_zeroDenominatorIsInvalidForRawMathHelper() public {
        // Accounting must guard this precondition; zero-NAV integration checks below do so.
        vm.expectRevert(stdError.divisionError);
        h.allocate(1, 1e18, 1, 0);
    }

    function testFuzz_signedRounding(uint96 rawPnl, uint64 rawTime, uint64 rawFactor) public view {
        uint256 pnl = uint256(rawPnl);
        uint256 total = uint256(rawTime) + 1;
        uint256 senior = total / 3;
        uint256 factor = uint256(rawFactor) % (1e18 + 1);
        // Independent bounded reference: this product cannot overflow uint256.
        int256 expected = int256(pnl * factor * senior / (total * 1e18));
        assertEq(h.allocate(int256(pnl), factor, senior, total), expected);
        assertEq(h.allocate(-int256(pnl), factor, senior, total), -expected);
    }
}

/// @notice Accounting-hook boundaries; decimals 1..18 match deployment support.
/// @dev Raw-unit tests use 1 smallest unit (one wei only for 18-decimal assets).
abstract contract AccountingBoundaryBase is StoredNavFixture {
    uint256 internal decimals_ = 18;
    function _conservative() internal pure virtual returns (bool);
    function _navDecimals() internal view override returns (uint256) { return decimals_; }
    function _initialCapital() internal pure override returns (uint256) { return 0; }
    function _implementation() internal override returns (address) {
        if (_isMtm()) {
            return address(new MTMAccounting(decimals_, false, true, false, true, _conservative(), true));
        }
        return address(new DYSAccounting(decimals_, false, true, false, true, _conservative()));
    }

    function _reset(uint256 decimals) internal {
        decimals_ = decimals;
        settled = 0;
        live = 0;
        setUp();
        pool.setCapacity(0); // Boundary losses must not silently obtain insurance.
    }

    function _assertViews() internal view {
        a.totalAssets();
        a.totalAssetsSettled();
        a.totalAssetsLiveAndSettled();
        a.maxDeposit(true);
        a.maxDeposit(false);
        a.maxWithdraw(true);
        a.maxWithdraw(false);
        _assertConservation("boundary conservation");
    }

    function test_allSupportedDecimalsZeroDustAndLargeCapital() public {
        for (uint256 decimals = 1; decimals <= 18; ++decimals) {
            _reset(decimals);
            uint256 unit = 10 ** decimals;
            _assertViews();
            uint256[6] memory amounts = [uint256(0), 1, unit - 1, unit, unit + 1, 1_000_000_000 * unit];
            for (uint256 i; i < amounts.length; ++i) {
                uint256 snapshot = vm.snapshotState();
                _deposit(amounts[i], amounts[i]);
                _assertViews();
                assertEq(a.nav(), 2 * amounts[i], "decimal-scaled deposit exact");
                if (amounts[i] > 0) {
                    _exit(1, 1);
                    _assertViews();
                    assertEq(a.nav(), 2 * amounts[i] - 2, "raw-unit exits exact");
                }
                assertTrue(vm.revertToState(snapshot));
            }
        }
    }

    function test_oneUnitGainRoundsSeniorDownAndLeavesRemainderWithJunior() public {
        for (uint256 decimals = 1; decimals <= 18; ++decimals) {
            _reset(decimals);
            uint256 capital = 1000 * 10 ** decimals;
            _deposit(capital, capital);
            _reconcile(2 * capital + 1);
            assertEq(a.srtBaseNav(), capital, "fractional Senior raw unit rounds to zero");
            assertEq(a.jrtBaseNav(), capital + 1, "Junior owns rounding remainder");
            _reconcile(2 * capital);
            assertEq(a.srtBaseNav(), capital, "Junior absorbs one-unit loss with floor disabled");
            assertEq(a.jrtBaseNav(), capital);
            _assertViews();
        }
    }

    function test_largeCapitalProjectionAndReconciliation() public {
        uint256[3] memory decimals = [uint256(6), 8, 18];
        for (uint256 d; d < decimals.length; ++d) {
            _reset(decimals[d]);
            uint256 capital = 1_000_000_000 * 10 ** decimals[d];
            _deposit(capital, capital);
            vm.warp(block.timestamp + 30 days);
            if (_isMtm()) {
                live += capital / 100;
            }
            _checkpoint();
            assertGt(a.srtPnLProjected(), 0, "large NAV exercises projection arithmetic");
            _assertViews();
            _reconcile(2 * capital + capital / 100);
            assertEq(a.srtPnLProjected(), 0, "projection cleared on reconciliation");
            assertEq(a.insuranceAmount(), 0);
            _assertViews();
        }
    }

    function test_terminalLossBoundaryHasExplicitPolicyRevert() public {
        uint256[3] memory decimals = [uint256(6), 8, 18];
        for (uint256 d; d < decimals.length; ++d) {
            _reset(decimals[d]);
            uint256 unit = 10 ** decimals[d];
            _deposit(unit + 1, unit);
            uint256 snapshot = vm.snapshotState();
            _reconcile(unit + 1);
            assertEq(a.jrtBaseNav(), unit);
            assertEq(a.srtBaseNav(), 1);
            assertTrue(vm.revertToState(snapshot));
            snapshot = vm.snapshotState();
            _reconcile(unit);
            assertEq(a.jrtBaseNav(), unit);
            assertEq(a.srtBaseNav(), 0);
            _assertViews();
            assertTrue(vm.revertToState(snapshot));
            vm.warp(block.timestamp + 1 days);
            settled = unit - 1;
            live = settled;
            observed = block.timestamp;
            vm.expectRevert("NavBelowMinimum");
            a.updateAccounting();
            assertEq(a.nav(), 2 * unit + 1, "failed update is atomic");
            _assertConservation("failed terminal update leaves stored identity intact");
        }
    }

    function test_feeRoundingAndValuationPriceBounds() public {
        _deposit(1000e18, 1000e18);
        a.setFeeRetentionBps(0.5e18, 0.5e18);
        a.accrueFee(true, 1);
        assertEq(a.reserveNav(), 0, "fractional reserve fee rounds down");
        a.accrueFee(false, 3);
        assertEq(a.reserveNav(), 1, "one raw unit goes to reserve");
        _assertConservation("fee rounding");
        vm.expectRevert("InvalidValuationPrice");
        a.setValuationPrice(0);
        vm.expectRevert("InvalidValuationPrice");
        a.setValuationPrice(0.0001e18 - 1);
        vm.expectRevert("InvalidValuationPrice");
        a.setValuationPrice(1e18 + 1);
        _price(0.0001e18);
        _assertViews();
        _price(0.0001e18 + 1);
        _assertViews();
        _price(1e18 - 1);
        _assertViews();
        _price(1e18);
        _assertViews();
    }
}

contract DYSAccountingBoundariesTest is AccountingBoundaryBase {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return true; }
}
contract DYSLiveAccountingBoundariesTest is AccountingBoundaryBase {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return false; }
}
contract MTMAccountingBoundariesTest is AccountingBoundaryBase {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure override returns (bool) { return true; }
}
contract MTMLiveAccountingBoundariesTest is AccountingBoundaryBase {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure override returns (bool) { return false; }
}
