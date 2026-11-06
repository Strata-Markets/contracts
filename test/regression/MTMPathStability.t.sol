// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";

/// @notice REC-02: live mark paths must not accumulate prior unrealized gains or losses.
/// @dev No flows or fees here: the independent expected split is 25% Senior / 75% Junior.
///      Insurance checks use a capacity-consuming pool mock, not the production middleware.
abstract contract MTMPathStabilityBase is StoredNavFixture {
    function _conservative() internal pure virtual returns (bool);
    function _isMtm() internal pure override returns (bool) { return true; }
    function _implementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, _conservative(), true));
    }

    function _mtm() internal view returns (MTMAccounting) {
        return MTMAccounting(address(a));
    }

    function _digest() internal view returns (bytes32) {
        MTMAccounting m = _mtm();
        (int128 net, uint128 losses) = m.srtBoughtProjection();
        bytes32 navs = keccak256(abi.encode(a.nav(), a.jrtBaseNav(), a.srtBaseNav(),
            m.jrtNavProjected(), a.reserveNav(), a.underwriterFeeNav(),
            a.insuranceAmount(), m.srtInsuranceFundNav(), pool.capacity()));
        bytes32 projections = keccak256(abi.encode(a.srtPnLProjected(), m.srtPaidProjected(),
            net, losses, m.srtPnLBenchmark(), m.srtProjectedPnLTime()));
        bytes32 clocks = keccak256(abi.encode(m.lastReconciliation(), m.epochStart(),
            m.lastAccrual(), m.navTimestamp(), m.srtNavTime(), m.navTime(), m.navTimeNet(),
            m.windowStartSrtNav(), m.windowNetFlows(), m.windowEnd()));
        return keccak256(abi.encode(navs, projections, clocks));
    }

    function _repeat() internal {
        bytes32 before = _digest();
        (uint256 j, uint256 s, uint256 r) = a.totalAssets();
        for (uint256 i; i < 5; ++i) {
            _checkpoint();
            assertEq(_digest(), before, "identical checkpoint must be idempotent");
            (uint256 j1, uint256 s1, uint256 r1) = a.totalAssets();
            assertEq(j1, j);
            assertEq(s1, s);
            assertEq(r1, r);
        }
    }

    function _prepare() internal {
        a.setFloorRate(0.01e18);
        pool.setCapacity(0);
        vm.warp(block.timestamp + 1 hours);
    }

    function _mark(int256 delta) internal {
        live = uint256(int256(2000e18) + delta);
        _checkpoint();
        int256 seniorPnl = delta / 4;
        assertEq(a.srtPnLProjected(), seniorPnl, "current mark only, no path accumulation");
        assertEq(a.srtBaseNav(), uint256(int256(1000e18) + seniorPnl));
        assertEq(a.jrtBaseNav(), uint256(int256(1000e18) - seniorPnl), "mirrored Senior projection");
        (uint256 j, uint256 s,) = a.totalAssets();
        assertEq(j, uint256(int256(1000e18) + delta - seniorPnl), "Junior live allocation");
        assertEq(s, a.srtBaseNav());
        assertEq(a.insuranceAmount(), 0);
        _repeat();
    }

    function test_gainThenBaseline() public {
        _prepare();
        _mark(40e18);
        _mark(0);
    }

    function test_lossThenBaseline() public {
        _prepare();
        _mark(-20e18);
        _mark(0);
    }

    function test_gainToLossAndLossToGain() public {
        _prepare();
        _mark(40e18);
        _mark(-20e18);
        _mark(80e18);
        _mark(-32e18);
        _mark(0);
    }

    function test_oscillationsAcrossTimeBeforeReconciliation() public {
        _prepare();
        int256[7] memory marks = [int256(40e18), -20e18, 80e18, -32e18, 0, 12e18, -4e18];
        uint256 anchor = _mtm().lastReconciliation();
        for (uint256 i; i < marks.length; ++i) {
            _mark(marks[i]);
            assertEq(_mtm().lastReconciliation(), anchor);
            vm.warp(block.timestamp + 1 hours);
        }
        _settle(20e18);
    }

    function _settle(int256 delta) internal {
        settled = uint256(int256(2000e18) + delta);
        live = settled;
        observed = block.timestamp;
        _checkpoint();
        assertEq(a.srtPnLProjected(), 0);
        assertEq(a.srtBaseNav(), uint256(int256(1000e18) + delta / 4), "settled gain/loss excludes old marks");
        assertEq(a.jrtBaseNav(), uint256(int256(1000e18) + delta - delta / 4));
        assertEq(_mtm().lastReconciliation(), observed);
        _repeat();
    }

    function test_reconciliationAboveBelowAndEqualLastLiveMark() public {
        _prepare();
        // All settlements differ from the stored 2,000 NAV. Equal means equal to the LIVE mark.
        int256[2] memory lastMarks = [int256(20e18), -20e18];
        int256[3] memory offsets = [int256(-8e18), 0, 8e18];
        for (uint256 i; i < lastMarks.length; ++i) {
            for (uint256 k; k < offsets.length; ++k) {
                uint256 snapshot = vm.snapshotState();
                _mark(60e18);
                _mark(-12e18);
                _mark(lastMarks[i]);
                vm.warp(block.timestamp + 1 hours);
                _settle(lastMarks[i] + offsets[k]);
                assertTrue(vm.revertToState(snapshot));
            }
        }
    }

    function test_repeatedCheckpointsWithValuationCoverage() public {
        a.setFloorRate(0.01e18);
        vm.warp(block.timestamp + 1 hours);
        live = 2040e18;
        _checkpoint();
        uint256 capacityBefore = pool.capacity();
        _price(0.4e18);
        assertGt(a.insuranceAmount(), 0, "active valuation claim");
        assertLt(pool.capacity(), capacityBefore, "coverage actually consumed");
        // First normal checkpoint follows the valuation setter's separate coverage pass.
        _checkpoint();
        _repeat();
        live = 1980e18;
        _checkpoint();
        _repeat();
        live = 2000e18;
        _checkpoint();
        _repeat();
    }

    function test_repeatedCheckpointsWithRealizedLossCoverage() public {
        _reconcile(500e18);
        assertGt(a.insuranceAmount(), 0, "loss waterfall requests coverage");
        assertLt(pool.capacity(), 100_000e18);
        _repeat();
    }

    function testFuzz_oscillationsDoNotRatchet(int64 rawA, int64 rawB, int64 rawC) public {
        _prepare();
        _mark(bound(int256(rawA), -32e18, 80e18));
        _mark(bound(int256(rawB), -32e18, 80e18));
        _mark(bound(int256(rawC), -32e18, 80e18));
        _mark(0);
    }
}

contract MTMConservativePathStabilityTest is MTMPathStabilityBase {
    function _conservative() internal pure override returns (bool) { return true; }
}
contract MTMLivePathStabilityTest is MTMPathStabilityBase {
    function _conservative() internal pure override returns (bool) { return false; }
}
