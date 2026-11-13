// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {RiskPremiumPower} from "../../contracts/tranches/accounting/premium/RiskPremiumPower.sol";
import {RiskPremiumStatic} from "../../contracts/tranches/accounting/premium/RiskPremiumStatic.sol";
import {UD60x18} from "@prb/math/src/ud60x18/ValueType.sol";

abstract contract DYSReconciliationRiskPremiumBase is StoredNavFixture {
    function _rates() internal pure virtual returns (bool);
    function _implementation() internal override returns (address) {
        return address(new DYSAccounting(18, false, true, _rates(), true, true));
    }
    function _isMtm() internal pure override returns (bool) { return false; }

    function test_reconciliationPremiumExcludesProjection() public {
        _checkPremium(false);
    }

    function test_reconciliationPremiumRetainsDepositsAndExits() public {
        _checkPremium(true);
    }

    function _checkPremium(bool flows) internal {
        DYSAccounting accounting_ = DYSAccounting(address(a));
        RiskPremiumPower model = new RiskPremiumPower(UD60x18.wrap(0), UD60x18.wrap(0.8e18), UD60x18.wrap(1e18));
        accounting_.setRiskModel(model); // Premium is 80% of the Senior ratio.
        a.setUnderwriterFeeBps(0.2e18);
        a.setReserveBps(0.1e18);
        vm.warp(block.timestamp + 30 days);
        _checkpoint();
        assertGt(a.srtPnLProjected(), 0);
        if (flows) {
            _deposit(200e18, 0);
            _exit(0, 50e18);
        }

        uint256 projection = uint256(a.srtPnLProjected());
        uint256 senior = a.srtBaseNav() - projection;
        uint256 junior = a.jrtBaseNav() + projection;
        uint256 expectedPremium = (senior * 1e18 / (senior + junior)) * 8 / 10;
        uint256 projectedPremium = (a.srtBaseNav() * 1e18 / (a.srtBaseNav() + accounting_.jrtNavProjected())) * 8 / 10;
        assertNotEq(expectedPremium, projectedPremium, "fixture distinguishes projected and reconstructed ratios");
        if (flows) {
            assertLt(expectedPremium, 0.4e18, "flows change the premium; it is not frozen at epoch start");
        } else {
            assertEq(expectedPremium, 0.4e18);
        }

        uint256 snapshot = vm.snapshotState();
        accounting_.setRiskModel(new RiskPremiumStatic(UD60x18.wrap(expectedPremium)));
        _settleGain();
        uint256[4] memory expected = _buckets();
        assertTrue(vm.revertToState(snapshot));
        _settleGain();
        uint256[4] memory actual = _buckets();
        for (uint256 i; i < actual.length; ++i) {
            assertEq(actual[i], expected[i], "dynamic allocation and fee match the reconstructed-ratio control");
        }
        assertEq(a.srtPnLProjected(), 0);
    }

    function _settleGain() internal {
        settled += 100e18;
        live = settled;
        observed = block.timestamp;
        reportedRate = 1.02e18;
        _checkpoint();
    }

    function _buckets() internal view returns (uint256[4] memory) {
        return [a.jrtBaseNav(), a.srtBaseNav(), a.reserveNav(), a.underwriterFeeNav()];
    }
}

contract DYSProportionalReconciliationRiskPremiumTest is DYSReconciliationRiskPremiumBase {
    function _rates() internal pure override returns (bool) { return false; }
}

contract DYSRateReconciliationRiskPremiumTest is DYSReconciliationRiskPremiumBase {
    function _rates() internal pure override returns (bool) { return true; }
}
