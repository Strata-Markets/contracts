// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {IAprPairFeed} from "../../contracts/tranches/interfaces/IAprPairFeed.sol";

/// @notice Exact fee economics with zero APR projection and a static 50% risk premium.
/// @dev The fixture is the CDO/strategy; token payouts are covered by FullStackSettlement.
abstract contract FeeAccountingPoliciesBase is StoredNavFixture {
    function latestRoundData() external view override returns (IAprPairFeed.TRound memory) {
        return IAprPairFeed.TRound(0, 0, uint64(block.timestamp), 1);
    }

    function _watermark() internal view returns (uint256) {
        return DYSAccounting(address(a)).feeWatermarkNav();
    }

    function test_watermarkChargesOnlyNewHighAndTracksCapitalFlows() public {
        a.setReserveBps(0.1e18);
        _reconcile(2200e18);
        assertEq(a.reserveNav(), 20e18);
        assertEq(_watermark(), 2200e18);
        _reconcile(2100e18);
        assertEq(_watermark(), 2200e18);
        uint256 reserveAfterLoss = a.reserveNav();
        _reconcile(2200e18);
        assertEq(a.reserveNav(), reserveAfterLoss, "recovery below high watermark is fee-free");
        _deposit(100e18, 100e18);
        assertEq(_watermark(), 2400e18);
        _exit(50e18, 50e18);
        assertEq(_watermark(), 2300e18);
        _reconcile(2400e18);
        assertEq(a.reserveNav(), reserveAfterLoss + 10e18, "only 100 is new gain");
        uint256 fees = a.reserveNav();
        _checkpoint();
        _checkpoint();
        assertEq(a.reserveNav(), fees, "no duplicate fee");
    }

    function test_underwriterFeeIsDeductedFromSeniorGain() public {
        a.setUnderwriterFeeBps(0.2e18);
        _reconcile(2200e18);
        // 200 gain * 1/2 Senior capital * (1 - 50% premium) = 50 gross Senior gain.
        // Underwriter fee = 50 * 50% premium * 20% fee rate = 5.
        assertEq(a.underwriterFeeNav(), 5e18);
        assertEq(a.srtBaseNav(), 1045e18);
        assertEq(a.jrtBaseNav(), 1150e18);
        uint256 watermark = _watermark();
        a.reduceUnderwriterFee(5e18);
        settled -= 5e18;
        live -= 5e18;
        assertEq(a.underwriterFeeNav(), 0);
        assertEq(_watermark(), watermark - 5e18);
        _checkpoint();
        vm.expectRevert();
        a.reduceUnderwriterFee(1);
    }

    function test_realizedClaimRepaymentPrecedesFeeAndGainAllocation() public {
        _reconcile(500e18);
        uint256 claim = a.insuranceAmount();
        assertGt(claim, 100e18);
        a.setReserveBps(0.1e18); // Explicit operator restoration after depletion.
        a.setUnderwriterFeeBps(0.2e18);
        uint256 senior = a.srtBaseNav();
        uint256 junior = a.jrtBaseNav();
        _reconcile(600e18);
        assertEq(a.insuranceAmount(), claim - 100e18);
        assertEq(a.srtBaseNav(), senior);
        assertEq(a.jrtBaseNav(), junior);
        assertEq(a.reserveNav(), 0);
        assertEq(a.underwriterFeeNav(), 0);
    }

    function test_reserveWithdrawalAndReinvestmentAdjustOnlyNetWatermark() public {
        a.setReserveBps(0.1e18);
        _reconcile(2200e18);
        uint256 junior = a.jrtBaseNav();
        uint256 senior = a.srtBaseNav();
        a.reduceReserve(20e18, 4e18, 6e18);
        settled -= 10e18;
        live -= 10e18;
        assertEq(a.reserveNav(), 0);
        assertEq(a.jrtBaseNav(), junior + 4e18);
        assertEq(a.srtBaseNav(), senior + 6e18);
        assertEq(a.nav(), 2190e18);
        assertEq(_watermark(), 2190e18);
        _checkpoint();
        vm.expectRevert();
        a.reduceReserve(1, 0, 0);
    }

    function _assertSuspended() internal view {
        DYSAccounting accounting_ = DYSAccounting(address(a));
        assertEq(accounting_.reserveBps(), 0);
        assertEq(accounting_.feeJrtRetentionBps(), 1e18);
        assertEq(accounting_.feeSrtRetentionBps(), 1e18);
    }

    function test_depegSuspensionPersistsAfterRecoveryUntilRestored() public {
        a.setFloorRate(0.01e18);
        a.setReserveBps(0.1e18);
        a.setFeeRetentionBps(0.5e18, 0.5e18);
        _price(0.8e18);
        _assertSuspended();
        a.accrueFee(true, 10e18);
        a.accrueFee(false, 10e18);
        assertEq(a.reserveNav(), 0);
        _price(1e18);
        _assertSuspended();
        assertEq(DYSAccounting(address(a)).floorRate(), 0.01e18, "depeg and recovery preserve floor");
        a.setFeeRetentionBps(0.5e18, 0.5e18);
        a.accrueFee(true, 10e18);
        a.accrueFee(false, 10e18);
        assertEq(a.reserveNav(), 10e18);
        _assertConservation("restored fee retention");
    }

    function test_depletionSuspendsFeesAndOpenClaimForcesSeniorRetention() public {
        a.setFloorRate(0.01e18);
        a.setReserveBps(0.1e18);
        a.setFeeRetentionBps(0.5e18, 0.5e18);
        _reconcile(500e18);
        _assertSuspended();
        assertEq(DYSAccounting(address(a)).floorRate(), 0, "depletion disables floor");
        assertGt(a.insuranceAmount(), 0);
        a.setFeeRetentionBps(0.5e18, 0.5e18);
        uint256 senior = a.srtBaseNav();
        a.accrueFee(false, 10e18);
        assertEq(a.srtBaseNav(), senior, "open claim overrides configured reserve share");
        assertEq(a.reserveNav(), 0);
        _assertConservation("insured fee retention");
    }
}

contract DYSFeeAccountingPoliciesTest is FeeAccountingPoliciesBase {
    function _implementation() internal override returns (address) {
        return address(new DYSAccounting(18, false, false, false, false, true));
    }
    function _isMtm() internal pure override returns (bool) { return false; }
}

contract MTMFeeAccountingPoliciesTest is FeeAccountingPoliciesBase {
    function _implementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, false, true, true));
    }
    function _isMtm() internal pure override returns (bool) { return true; }
}
