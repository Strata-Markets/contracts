// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {BoughtProjectionTestLib} from "../utils/BoughtProjectionTestLib.sol";

interface IEpochTrackers {
    function lastReconciliation() external view returns (uint256);
    function srtPaidProjected() external view returns (uint256);
}

/// @notice Full accounting-hook cycles at par, without fees or insurance.
/// @dev Asset flows are explicit; share pricing is covered by separate Tranche integrations.
abstract contract AccountingEpochCycleBase is StoredNavFixture {
    function _conservative() internal pure virtual returns (bool);

    function _implementation() internal override returns (address) {
        if (_isMtm()) {
            return address(new MTMAccounting(18, false, true, false, true, _conservative(), true));
        }
        return address(new DYSAccounting(18, false, true, false, true, _conservative()));
    }

    function _anchor() internal view returns (uint256) {
        return IEpochTrackers(address(a)).lastReconciliation();
    }

    function _cleared() internal view {
        assertEq(a.srtPnLProjected(), 0, "reconciled projection");
        assertEq(IEpochTrackers(address(a)).srtPaidProjected(), 0, "reconciled paid projection");
        BoughtProjectionTestLib.Projection memory b = BoughtProjectionTestLib.read(address(a));
        assertEq(b.net, 0, "reconciled purchased net");
        assertEq(b.losses, 0, "reconciled purchased losses");
    }

    function _publish(uint256 value) internal {
        settled = value;
        live = value;
        observed = block.timestamp;
        (uint256 junior, uint256 senior, uint256 reserve) = a.totalAssets();
        _checkpoint();
        assertEq(a.jrtBaseNav(), junior, "settlement matches Junior preview");
        assertEq(a.srtBaseNav(), senior, "settlement matches Senior preview");
        assertEq(a.reserveNav(), reserve, "settlement matches reserve preview");
        assertEq(a.nav(), value);
        assertEq(_anchor(), block.timestamp, "genuine reconciliation advances epoch");
        assertEq(a.insuranceAmount(), 0);
        _cleared();
    }

    function _cycle(int256 pnl) internal {
        pool.setCapacity(0);
        // Enable proportional negative Senior PnL with the supported 1% daily floor.
        a.setFloorRate(0.01e18);
        uint256 initialAnchor = _anchor();
        vm.warp(block.timestamp + 6 hours);
        if (_isMtm()) {
            live = pnl < 0 ? 1900e18 : 2100e18;
        }
        _checkpoint();
        if (_isMtm() && pnl < 0) {
            assertLt(a.srtPnLProjected(), 0, "exercise negative MTM projection");
        } else {
            assertGt(a.srtPnLProjected(), 0, "exercise positive projection");
        }
        assertEq(_anchor(), initialAnchor, "projection does not reconcile");
        _deposit(200e18, 300e18);
        vm.warp(block.timestamp + 6 hours);
        _checkpoint();
        _exit(150e18, 250e18);
        assertEq(a.nav(), 2100e18, "deposits minus exits are not yield");
        assertEq(_anchor(), initialAnchor, "flows do not close epoch");

        vm.warp(block.timestamp + 12 hours);
        uint256 finalAssets = uint256(int256(2100e18) + pnl);
        assertEq(int256(finalAssets + 400e18) - int256(2000e18 + 500e18), pnl,
            "economic PnL excludes all user flows");
        if (pnl == 0) {
            // A newer timestamp with unchanged settled NAV is NOT a reconciliation.
            settled = finalAssets;
            live = finalAssets;
            observed = block.timestamp;
            _checkpoint();
            assertEq(_anchor(), initialAnchor, "flat observation keeps original epoch open");
            assertEq(a.nav(), 2100e18);
            if (!_isMtm()) {
                assertGt(a.srtPnLProjected(), 0, "DYS APR projection has not been reset");
            }
            // A real later gain closes the combined interval; do not manufacture a one-wei close.
            vm.warp(block.timestamp + 1 days);
            finalAssets += 20e18;
        }
        _publish(finalAssets);
        uint256 nextAnchor = _anchor();
        uint256 settledSenior = a.srtBaseNav();
        uint256 settledJunior = a.jrtBaseNav();
        _checkpoint();
        assertEq(a.srtBaseNav(), settledSenior, "same-block settlement is idempotent");
        assertEq(a.jrtBaseNav(), settledJunior);
        _cleared();

        // The next epoch starts with cleared trackers, accepts flows, then closes independently.
        _deposit(50e18, 50e18);
        vm.warp(block.timestamp + 6 hours);
        if (_isMtm()) {
            live += 40e18;
        }
        _checkpoint();
        assertGt(a.srtPnLProjected(), 0, "fresh next-epoch projection");
        assertEq(_anchor(), nextAnchor);
        _exit(25e18, 25e18);
        vm.warp(block.timestamp + 18 hours);
        _publish(finalAssets + 50e18 + 40e18);
        assertEq(a.nav() + 50e18 - 100e18 - finalAssets, 40e18, "next epoch economic gain");
    }

    function test_positiveEpochFullCycle() public { _cycle(100e18); }
    function test_negativeEpochFullCycle() public { _cycle(-100e18); }
    function test_zeroEconomicPnlKeepsEpochOpenUntilChangedNav() public { _cycle(0); }
}

contract DYSEpochCyclesTest is AccountingEpochCycleBase {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return true; }
}
contract DYSLiveEpochCyclesTest is AccountingEpochCycleBase {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return false; }
}
contract MTMEpochCyclesTest is AccountingEpochCycleBase {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure override returns (bool) { return true; }
}
contract MTMLiveEpochCyclesTest is AccountingEpochCycleBase {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure override returns (bool) { return false; }
}
