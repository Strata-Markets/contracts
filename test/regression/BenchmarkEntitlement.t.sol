// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {IAprPairFeed} from "../../contracts/tranches/interfaces/IAprPairFeed.sol";
import {AccessControlManager} from "../../contracts/governance/AccessControlManager.sol";

/// @notice YIELD-01: new headroom-limited accrual versus preserved entitlement in the waterfall.
abstract contract BenchmarkEntitlementBase is StoredNavFixture {
    int64 internal target = 100_000_000_000; // 10%, in the feed's 12-decimal format.
    function _mtmProjection() internal pure virtual returns (bool);
    function _implementation() internal override returns (address) {
        if (_isMtm()) {
            return address(new MTMAccounting(18, true, true, false, true, true, _mtmProjection()));
        }
        return address(new DYSAccounting(18, true, true, false, true, true));
    }
    function latestRoundData() external view override returns (IAprPairFeed.TRound memory) {
        return IAprPairFeed.TRound(target, 0, uint64(block.timestamp), 1);
    }
    function _m() internal view returns (MTMAccounting) { return MTMAccounting(address(a)); }
    function _benchmark() internal view returns (uint256) { return _m().srtPnLBenchmark(); }
    function _apr(int64 value) internal {
        AccessControlManager(address(_m().acm())).grantRole(keccak256("UPDATER_FEED_ROLE"), address(this));
        target = value;
        a.onAprChanged(); // Checkpoints elapsed time at the old APR before loading the new feed value.
    }
    function _settle(uint256 value) internal {
        settled = value;
        live = value;
        observed = block.timestamp;
        _checkpoint();
        assertEq(_benchmark(), 0, "entitlement cleared only after reconciliation");
        assertEq(a.srtPnLProjected(), 0);
    }

    function test_continuousAccrualWithFlatRisingAndFallingMarks() public {
        uint256[4] memory marks = [uint256(2000e18), 2040e18, 1980e18, 2000e18];
        for (uint256 i; i < marks.length; ++i) {
            uint256 senior = a.srtBaseNav();
            uint256 before = _benchmark();
            vm.warp(block.timestamp + 1 days);
            live = marks[i];
            _checkpoint();
            uint256 expected = senior / 3650; // 10% annual accrual over one day.
            assertApproxEqAbs(_benchmark() - before, expected, 2000, "continuous benchmark independent of mark direction");
            uint256 accrued = _benchmark();
            _checkpoint();
            assertEq(_benchmark(), accrued, "same-time checkpoint does not duplicate entitlement");
        }
    }

    function test_finalUncheckpointedIntervalAndRepeatedReconciliation() public {
        vm.warp(block.timestamp + 365 days);
        _settle(2001e18);
        assertEq(a.srtBaseNav(), 1100e18, "final interval contributes 100 benchmark");
        _checkpoint();
        assertEq(a.srtBaseNav(), 1100e18, "repeated reconciliation input does not repay benchmark");
        vm.warp(block.timestamp + 365 days);
        _settle(2002e18);
        assertEq(a.srtBaseNav(), 1210e18, "next epoch earns only its own 110 benchmark");
    }

    function test_aprChangeCheckpointsOldRateAndZeroPreservesEntitlement() public {
        vm.warp(block.timestamp + 365 days);
        _apr(200_000_000_000);
        assertEq(_benchmark(), 100e18, "old interval uses 10%, not new 20%");
        uint256 senior = a.srtBaseNav();
        vm.warp(block.timestamp + 365 days);
        _apr(0);
        uint256 entitlement = 100e18 + senior / 5;
        assertEq(_benchmark(), entitlement, "second interval uses 20%");
        vm.warp(block.timestamp + 365 days);
        _checkpoint();
        assertEq(_benchmark(), entitlement, "zero APR preserves existing entitlement");
        vm.warp(block.timestamp + 365 days);
        _settle(2001e18);
        assertEq(a.srtBaseNav(), 1000e18 + entitlement, "zero APR does not cancel payment");
        vm.warp(block.timestamp + 365 days);
        _settle(2002e18);
        assertEq(_benchmark(), 0);
        assertLt(a.srtBaseNav(), 1000e18 + entitlement + 1e18, "old entitlement is not paid again");
    }

    function test_headroomCapsFinalIntervalAndRepeatedProjection() public {
        _exit(998e18, 0); // Junior=2, so at most one new asset of benchmark is supportable.
        uint256 snapshot = vm.snapshotState();
        vm.warp(block.timestamp + 365 days);
        _settle(1003e18);
        assertEq(a.srtBaseNav(), 1001e18, "final interval capped to one asset of headroom");
        assertEq(a.insuranceAmount(), 0);
        assertTrue(vm.revertToState(snapshot));
        for (uint256 i; i < 4; ++i) {
            vm.warp(block.timestamp + 365 days);
            _checkpoint();
            assertLe(_benchmark(), 1e18, "same thin headroom cannot support repeated accrual");
        }
    }

    function test_preservedEntitlementCanConsumeReserve() public {
        a.setFeeRetentionBps(0, 0);
        a.accrueFee(true, 300e18);
        assertEq(a.reserveNav(), 300e18);
        vm.warp(block.timestamp + 365 days);
        _apr(0);
        uint256 entitlement = _benchmark();
        assertEq(entitlement, 100e18);
        vm.warp(block.timestamp + 1 days);
        _settle(1200e18);
        assertEq(a.jrtBaseNav(), 1e18);
        assertEq(a.srtBaseNav(), 1000e18 + entitlement);
        assertEq(a.reserveNav(), 99e18, "reserve funds remaining principal and preserved yield");
        assertEq(a.insuranceAmount(), 0);
        assertEq(pool.capacity(), 100_000e18);
    }

    function test_preservedEntitlementCanConsumeInsurance() public {
        vm.warp(block.timestamp + 365 days);
        _apr(0);
        uint256 entitlement = _benchmark();
        assertEq(entitlement, 100e18);
        vm.warp(block.timestamp + 1 days);
        _settle(500e18);
        assertEq(a.jrtBaseNav(), 1e18);
        assertEq(a.srtBaseNav(), 1000e18 + entitlement);
        assertEq(a.insuranceAmount(), 501e18 + entitlement, "insurance funds principal and accrued benchmark");
        assertEq(100_000e18 - pool.capacity(), a.insuranceAmount());
        _apr(100_000_000_000);
        uint256 claim = a.insuranceAmount();
        uint256 capacity = pool.capacity();
        vm.warp(block.timestamp + 365 days);
        _checkpoint();
        assertEq(_benchmark(), 0, "positive APR cannot accrue while Junior is depleted");
        assertEq(a.insuranceAmount(), claim);
        assertEq(pool.capacity(), capacity);
    }

    function test_finalIntervalEntitlementSurvivesLossAtReconciliation() public {
        vm.warp(block.timestamp + 365 days);
        _checkpoint();
        assertEq(_benchmark(), 100e18);
        assertEq(a.srtBaseNav(), 1100e18);
        vm.warp(block.timestamp + 365 days);
        // The starting Junior headroom supports another 110, even though this new observation
        // reveals a loss that exhausts Junior. Neither the earlier 100 nor the final 110 is cancelled.
        _settle(500e18);
        assertEq(a.srtBaseNav(), 1210e18);
        assertEq(a.jrtBaseNav(), 1e18);
        assertEq(a.insuranceAmount(), 711e18);
        uint256 capacity = pool.capacity();
        vm.warp(block.timestamp + 365 days);
        _checkpoint();
        assertEq(_benchmark(), 0, "interval starting depleted adds no benchmark");
        assertEq(pool.capacity(), capacity);
    }
}

contract DYSBenchmarkEntitlementTest is BenchmarkEntitlementBase {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _mtmProjection() internal pure override returns (bool) { return false; }
}
contract MTMBenchmarkEntitlementTest is BenchmarkEntitlementBase {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _mtmProjection() internal pure override returns (bool) { return true; }
}
contract MTMAprBenchmarkEntitlementTest is BenchmarkEntitlementBase {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _mtmProjection() internal pure override returns (bool) { return false; }
}
