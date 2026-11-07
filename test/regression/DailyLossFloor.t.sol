// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";

/// @notice FLOOR-01: daily baseline, inactivity allowance, flows and valuation-credit adjustments.
abstract contract DailyLossFloorBase is StoredNavFixture {
    function _implementation() internal override returns (address) {
        if (_isMtm()) {
            return address(new MTMAccounting(18, false, true, false, true, true, true));
        }
        return address(new DYSAccounting(18, false, true, false, true, true));
    }
    function _m() internal view returns (MTMAccounting) { return MTMAccounting(address(a)); }
    function _baseline() internal view returns (int256) {
        return int256(_m().windowStartSrtNav()) + _m().windowNetFlows();
    }
    function _settle(uint256 assets) internal {
        settled = assets;
        live = assets;
        observed = block.timestamp;
        (uint256 jp, uint256 sp, uint256 rp) = a.totalAssets();
        _checkpoint();
        assertEq(a.jrtBaseNav(), jp, "Junior floor preview");
        assertEq(a.srtBaseNav(), sp, "Senior floor preview");
        assertEq(a.reserveNav(), rp, "reserve floor preview");
    }

    function test_oneSecondBeforeAtAndAfterRollover() public {
        a.setFloorRate(0.01e18);
        uint256 end = _m().windowEnd();
        for (uint256 i; i < 3; ++i) {
            uint256 snapshot = vm.snapshotState();
            uint256 timestamp = end - 1 + i;
            vm.warp(timestamp);
            uint256 allowedRate = i == 2 ? uint256(0.01e18) * (1 days + 1) / 1 days : 0.01e18;
            uint256 expected = 1000e18 * (1e18 - allowedRate) / 1e18;
            _settle(1600e18); // Unfloored Senior loss would be 100.
            assertEq(a.srtBaseNav(), expected);
            assertEq(a.jrtBaseNav(), 1600e18 - expected);
            if (timestamp < end) {
                assertEq(_m().windowEnd(), end);
                assertEq(_baseline(), 1000e18);
            } else {
                assertEq(_m().windowEnd(), timestamp + 1 days);
                assertEq(_baseline(), int256(expected), "rollover rebases after applying old floor");
                assertEq(_m().windowNetFlows(), 0);
            }
            _checkpoint();
            assertEq(a.srtBaseNav(), expected, "same-time checkpoint cannot reopen loss budget");
            assertTrue(vm.revertToState(snapshot));
        }
    }

    function test_multipleDaysInactivityAndSaturation() public {
        a.setFloorRate(0.01e18);
        uint256 start = block.timestamp;
        uint256[3] memory daysElapsed = [uint256(2), 3, 120];
        for (uint256 i; i < daysElapsed.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            vm.warp(start + daysElapsed[i] * 1 days);
            _settle(1600e18);
            uint256 expected = daysElapsed[i] == 120 ? 900e18 : 1000e18 - daysElapsed[i] * 10e18;
            assertEq(a.srtBaseNav(), expected, "inactivity extends allowance, clamped at zero floor");
            assertEq(_baseline(), int256(expected));
            assertEq(_m().windowEnd(), block.timestamp + 1 days);
            assertTrue(vm.revertToState(snapshot));
        }
    }

    function test_repeatedLossWithinWindowThenNextWindow() public {
        a.setFloorRate(0.01e18);
        uint256 end = _m().windowEnd();
        vm.warp(block.timestamp + 1 hours);
        _settle(1800e18);
        assertEq(a.srtBaseNav(), 990e18);
        vm.warp(block.timestamp + 1 hours);
        _settle(1600e18);
        assertEq(a.srtBaseNav(), 990e18, "no second daily allowance within same window");
        vm.warp(end);
        _settle(1500e18);
        assertEq(a.srtBaseNav(), 990e18, "boundary settlement first uses old baseline");
        assertEq(_baseline(), 990e18);
        vm.warp(end + 1);
        _settle(1400e18);
        assertEq(a.srtBaseNav(), 980.1e18, "new window protects 99% of rebased position");
    }

    function test_depositsExitsAndFeesAdjustBaseline() public {
        a.setFloorRate(0.01e18);
        _deposit(100e18, 200e18);
        assertEq(_baseline(), 1200e18, "Senior deposit adds baseline; Junior deposit does not");
        _exit(50e18, 100e18);
        assertEq(_baseline(), 1100e18);
        a.setFeeRetentionBps(0.5e18, 0.5e18);
        a.accrueFee(true, 10e18);
        assertEq(_baseline(), 1100e18, "Junior fee has no Senior floor effect");
        a.accrueFee(false, 10e18);
        assertEq(_baseline(), 1095e18, "only Senior fee moved to reserve reduces baseline");
        vm.warp(block.timestamp + 1 hours);
        _settle(1950e18);
        assertEq(a.srtBaseNav(), 1084.05e18, "99% of flow-adjusted baseline");
    }

    function test_valuationCreditAddsAndUnwindsBeforeRollover() public {
        a.setFloorRate(0.01e18);
        _price(0.4e18);
        uint256 credit = _m().srtInsuranceFundNav();
        assertGt(credit, 0);
        assertEq(_m().floorRate(), 0, "insurance disables the floor");
        assertEq(_baseline(), int256(1000e18 + credit), "baseline still tracks valuation credit");
        _price(0.45e18);
        uint256 reducedCredit = _m().srtInsuranceFundNav();
        assertLt(reducedCredit, credit);
        assertEq(_baseline(), int256(1000e18 + reducedCredit));
        _price(1e18);
        assertEq(_baseline(), 1000e18, "credit unwind restores principal baseline");
        assertEq(_m().srtInsuranceFundNav(), 0);
        assertEq(_m().floorRate(), 0, "recovery does not restore the floor");
        a.setFloorRate(0.01e18); // Restore explicitly after recovery.
        vm.warp(block.timestamp + 1 hours);
        _settle(1600e18);
        assertEq(a.srtBaseNav(), 990e18, "cancelled credit cannot inflate floor");
    }

    function test_valuationCreditUnwindAfterWindowExpiry() public {
        a.setFloorRate(0.01e18);
        _price(0.4e18);
        vm.warp(_m().windowEnd());
        // No elapsed projection can accrue with Junior effectively depleted.
        settled = 2001e18;
        live = settled;
        observed = block.timestamp;
        _checkpoint();
        int256 before = _baseline();
        uint256 credit = _m().srtInsuranceFundNav();
        assertGt(credit, 0);
        _price(1e18);
        assertEq(_baseline(), before - int256(credit), "unwind adjusts baseline after window expiry");
        assertEq(_m().floorRate(), 0);
        assertEq(_m().srtInsuranceFundNav(), 0);
        assertEq(_baseline(), int256(a.srtBaseNav()));
    }
}

contract DYSDailyLossFloorTest is DailyLossFloorBase {
    function _isMtm() internal pure override returns (bool) { return false; }
}
contract MTMDailyLossFloorTest is DailyLossFloorBase {
    function _isMtm() internal pure override returns (bool) { return true; }
}
