// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";

/// @notice REC-04: preceding balances own the elapsed interval, not balances written by its closing action.
abstract contract AssetTimeAllocationBase is StoredNavFixture {
    function _rates() internal pure virtual returns (bool);
    function _implementation() internal override returns (address) {
        if (_isMtm()) {
            return address(new MTMAccounting(18, false, true, _rates(), true, false, true));
        }
        return address(new DYSAccounting(18, false, true, _rates(), true, false));
    }
    // This strategy publishes fresh settled observations even within the same block.
    function totalStrategyAssetsSnapshot(uint256, uint256)
        external view override returns (uint256, uint256, uint256, uint256)
    {
        return (settled, observed, live, block.timestamp);
    }
    function _state() internal view returns (MTMAccounting) { return MTMAccounting(address(a)); }

    struct Interval {
        uint256 senior;
        uint256 gross;
        uint256 net;
        uint256 projection;
        uint256 seniorWeight;
        uint256 grossWeight;
        uint256 netWeight;
        uint256 projectionWeight;
        uint256 at;
    }

    function _before() internal view returns (Interval memory v) {
        MTMAccounting m = _state();
        v.senior = m.srtNavTime();
        v.gross = m.navTime();
        v.net = m.navTimeNet();
        v.projection = m.srtProjectedPnLTime();
        int256 p = a.srtPnLProjected() - int256(m.srtPaidProjected());
        uint256 restoredSenior = a.srtBaseNav();
        if (_isMtm() && p < 0) { restoredSenior += uint256(-p); }
        v.seniorWeight = restoredSenior > a.insuranceAmount() ? restoredSenior - a.insuranceAmount() : 0;
        v.grossWeight = a.srtBaseNav() + m.jrtNavProjected() + a.reserveNav();
        v.netWeight = a.nav();
        v.projectionWeight = p > 0 ? uint256(p) : 0;
        v.at = m.lastAccrual();
    }

    function _accrued(Interval memory v) internal view {
        uint256 dt = block.timestamp - v.at;
        assertEq(_state().srtNavTime(), v.senior + v.seniorWeight * dt, "preceding Senior balance minus claim");
        assertEq(_state().navTime(), v.gross + v.grossWeight * dt, "preceding gross balance");
        assertEq(_state().navTimeNet(), v.net + v.netWeight * dt, "preceding strategy NAV");
        assertEq(_state().srtProjectedPnLTime(), v.projection + v.projectionWeight * dt, "preceding unpaid positive projection");
        assertEq(_state().lastAccrual(), block.timestamp);
    }

    function _settle(uint256 value) internal {
        settled = value;
        live = value;
        observed = block.timestamp;
        _checkpoint();
        MTMAccounting m = _state();
        assertEq(m.srtNavTime(), 0);
        assertEq(m.navTime(), 0);
        assertEq(m.navTimeNet(), 0);
        assertEq(m.srtProjectedPnLTime(), 0);
        assertEq(a.srtPnLProjected(), 0);
        assertEq(m.srtPaidProjected(), 0);
        (int128 net, uint128 losses) = m.srtBoughtProjection();
        assertEq(net, 0);
        assertEq(losses, 0);
        assertEq(m.epochStart(), block.timestamp);
        assertEq(m.lastAccrual(), block.timestamp);
    }

    function test_depositExitAndFeesUsePrecedingBalances() public {
        Interval memory v = _before();
        vm.warp(block.timestamp + 2 hours);
        _deposit(100e18, 200e18);
        _accrued(v);
        v = _before();
        vm.warp(block.timestamp + 3 hours);
        _exit(50e18, 100e18);
        _accrued(v);
        a.setFeeRetentionBps(0.5e18, 0.5e18);
        v = _before();
        vm.warp(block.timestamp + 4 hours);
        a.accrueFee(false, 10e18);
        _accrued(v);
        v = _before();
        vm.warp(block.timestamp + 1 hours);
        a.accrueFee(true, 10e18);
        _accrued(v);
        _assertConservation("fee transfers preserve assets");
        vm.warp(block.timestamp + 1 hours);
        reportedRate = 1.02e18;
        _settle(settled + 100e18);
    }

    function test_projectionChangesApplyOnlyToFollowingInterval() public {
        a.setFloorRate(0.01e18);
        Interval memory v = _before();
        vm.warp(block.timestamp + 2 hours);
        reportedRate = 1.01e18;
        if (_isMtm()) { live = 2040e18; }
        _checkpoint();
        _accrued(v);
        assertGt(a.srtPnLProjected(), 0);
        v = _before();
        vm.warp(block.timestamp + 3 hours);
        if (_isMtm()) { live = 1980e18; reportedRate = 0.99e18; }
        _checkpoint();
        _accrued(v);
        if (_isMtm()) { assertLt(a.srtPnLProjected(), 0); }
        v = _before();
        vm.warp(block.timestamp + 2 hours);
        live = settled;
        reportedRate = 1e18;
        _checkpoint();
        _accrued(v);
        // Negative MTM projection restores Senior exposure directly, never negative projection-time.
        if (_isMtm()) {
            assertEq(v.seniorWeight, 1000e18);
            assertEq(v.projectionWeight, 0);
        }
        vm.warp(block.timestamp + 1 hours);
        _settle(2020e18);
    }

    function test_valuationClaimFundingExitAndRecoveryIntervals() public {
        Interval memory v = _before();
        vm.warp(block.timestamp + 1 hours);
        _price(0.4e18);
        _accrued(v);
        assertGt(a.insuranceAmount(), 0);
        v = _before();
        assertLt(v.seniorWeight, a.srtBaseNav(), "insurance NAV excluded");
        vm.warp(block.timestamp + 2 hours);
        _checkpoint();
        _accrued(v);
        v = _before();
        _fund(a.insuranceAmount());
        _accrued(v); // Funding alone neither advances time nor changes accounting capital.
        vm.warp(block.timestamp + 1 hours);
        _exit(0, 10e18);
        _accrued(v);
        v = _before();
        vm.warp(block.timestamp + 1 hours);
        _price(1e18);
        _accrued(v);
        assertEq(_state().srtInsuranceFundNav(), 0);
        v = _before();
        vm.warp(block.timestamp + 1 hours);
        _checkpoint();
        _accrued(v);
    }

    function test_realizedClaimAndWriteDownIntervals() public {
        vm.warp(block.timestamp + 1 days);
        _settle(500e18);
        assertGt(a.insuranceAmount(), 0);
        Interval memory v = _before();
        vm.warp(block.timestamp + 2 hours);
        _checkpoint();
        _accrued(v);
        v = _before();
        vm.warp(block.timestamp + 1 hours);
        _checkpoint(); // StrataCDO.writeDownInsuranceClaim checkpoints before calling the accounting hook.
        a.writeDownInsuranceClaim(0, type(uint256).max);
        _accrued(v);
        assertEq(a.insuranceAmount(), 0);
        v = _before();
        vm.warp(block.timestamp + 1 hours);
        _checkpoint();
        _accrued(v);
    }

    function test_sameBlockFallbackDoesNotDivideByZero() public {
        _settle(2100e18);
        uint256 expected = _rates() ? 1000e18 : 1025e18;
        assertEq(a.srtBaseNav(), expected, "zero-duration rate gain is zero; NAV mode uses spot weights");
        assertEq(a.jrtBaseNav(), 2100e18 - expected);
    }

    function test_gainUnwindResetsTimeAndUsesRemainingClaimNextInterval() public {
        vm.warp(block.timestamp + 1 days);
        _settle(500e18);
        uint256 claim = a.insuranceAmount();
        vm.warp(block.timestamp + 2 hours);
        _checkpoint();
        assertGt(_state().srtNavTime(), 0);
        vm.warp(block.timestamp + 2 hours);
        _settle(600e18);
        assertEq(a.insuranceAmount(), claim - 100e18, "gain repays realized claim before yield allocation");
        Interval memory v = _before();
        assertEq(v.seniorWeight, 599e18, "repaid claim restores strategy-backed Senior exposure");
        vm.warp(block.timestamp + 1 hours);
        _checkpoint();
        _accrued(v);
    }

    function test_zeroStartingRateFallsBackThenSeedsRate() public {
        reportedRate = 0;
        settled = 0;
        live = 0;
        setUp();
        assertEq(_state().strategyRate(), 0);
        vm.warp(block.timestamp + 1 days);
        reportedRate = 1.02e18;
        _settle(2100e18);
        assertEq(a.srtBaseNav(), 1025e18, "zero starting rate uses proportional NAV allocation");
        if (_rates()) { assertEq(_state().strategyRate(), reportedRate); }
    }

    function test_positiveAndNegativeSourceRetainSign() public {
        a.setFloorRate(0.01e18);
        uint256 snapshot = vm.snapshotState();
        vm.warp(block.timestamp + 1 days);
        reportedRate = 1.01e18;
        _settle(2020e18);
        assertEq(a.srtBaseNav(), 1005e18);
        assertTrue(vm.revertToState(snapshot));
        vm.warp(block.timestamp + 1 days);
        reportedRate = 0.99e18;
        _settle(1980e18);
        assertEq(a.srtBaseNav(), 995e18);
    }
}

contract DYSNavAssetTimeTest is AssetTimeAllocationBase {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _rates() internal pure override returns (bool) { return false; }
}
contract DYSRateAssetTimeTest is AssetTimeAllocationBase {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _rates() internal pure override returns (bool) { return true; }
}
contract MTMNavAssetTimeTest is AssetTimeAllocationBase {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _rates() internal pure override returns (bool) { return false; }
}
contract MTMRateAssetTimeTest is AssetTimeAllocationBase {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _rates() internal pure override returns (bool) { return true; }
}
