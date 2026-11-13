// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {BoughtProjectionTestLib} from "../utils/BoughtProjectionTestLib.sol";

interface IProjectionTrackers {
    function jrtNavProjected() external view returns (uint256);
    function srtPaidProjected() external view returns (uint256);
    function srtInsuranceFundNav() external view returns (uint256);
}

/// @notice ACC-02: reconstruct allocation from an independently known starting position.
/// @dev Default fixtures isolate projection at par; explicit scenarios enable fees and valuation credit.
///      Flows exercise real accounting hooks; share pricing remains a separate integration test.
abstract contract ProjectionReconstructionBase is StoredNavFixture {
    function _conservative() internal pure virtual returns (bool);

    struct ProjectionState {
        uint256 senior;
        uint256 junior;
        int256 projected;
        uint256 paid;
        int256 bought;
        uint256 boughtLosses;
    }

    function _state() internal view returns (ProjectionState memory s) {
        BoughtProjectionTestLib.Projection memory b = BoughtProjectionTestLib.read(address(a));
        s = ProjectionState(a.srtBaseNav(), a.jrtBaseNav(), a.srtPnLProjected(),
            IProjectionTrackers(address(a)).srtPaidProjected(), b.net, b.losses);
        if (!_isMtm()) {
            assertGe(s.projected, 0, "DYS projection cannot become negative");
            assertGe(s.bought, 0, "DYS purchased projection cannot become negative");
            assertEq(s.boughtLosses, 0, "DYS has no purchased losses");
        }
        assertGe(s.bought + int256(s.boughtLosses), 0, "unmatched purchased gains cannot be negative");
        if (_conservative()) {
            assertEq(s.paid, 0, "conservative mode never pays projection");
            assertEq(s.bought, 0, "conservative mode does not track purchases");
            assertEq(s.boughtLosses, 0, "conservative mode does not track purchased losses");
        }
    }

    function _assertReconstruction(uint256 expectedJunior, uint256 expectedSenior) internal view {
        ProjectionState memory s = _state();
        int256 embedded = s.projected - int256(s.paid);
        // Purchased projection describes flow attribution, not extra unrealized capital.
        assertEq(int256(s.senior) - embedded, int256(expectedSenior), "reconstructed Senior allocation");
        assertEq(int256(s.junior) + embedded, int256(expectedJunior), "mirrored projection returned to Junior");
        (uint256 junior, uint256 senior,) = a.totalAssetsSettled();
        assertEq(junior, expectedJunior, "settled Junior view");
        assertEq(senior, expectedSenior, "settled Senior view");
        (,, uint256 combinedJunior, uint256 combinedSenior) = a.totalAssetsLiveAndSettled();
        assertEq(combinedJunior, expectedJunior, "combined settled Junior view");
        assertEq(combinedSenior, expectedSenior, "combined settled Senior view");
        _assertConservation("projection conservation");
    }

    function _positive() internal {
        vm.warp(block.timestamp + 6 hours);
        if (_isMtm()) { live = 2100e18; }
        _checkpoint();
        assertGt(a.srtPnLProjected(), 0, "positive projection exercised");
        _assertReconstruction(1000e18, 1000e18);
    }

    function _assertTrackersCleared() internal view {
        ProjectionState memory s = _state();
        assertEq(s.projected, 0, "reconciliation clears projected PnL");
        assertEq(s.paid, 0, "reconciliation clears paid projection");
        assertEq(s.bought, 0, "reconciliation clears purchased net");
        assertEq(s.boughtLosses, 0, "reconciliation clears purchased losses");
    }

    function _assertStateNear(ProjectionState memory expected) internal view {
        ProjectionState memory s = _state();
        // Only division dust from a deposit/exit pair is tolerated, not an economic percentage.
        assertApproxEqAbs(s.senior, expected.senior, 2, "Senior allocation preserved");
        assertApproxEqAbs(s.junior, expected.junior, 2, "Junior allocation preserved");
        assertApproxEqAbs(s.projected, expected.projected, 2, "projection preserved");
        assertApproxEqAbs(s.paid, expected.paid, 2, "no phantom paid projection");
        assertApproxEqAbs(s.bought, expected.bought, 2, "purchased net preserved");
        assertApproxEqAbs(s.boughtLosses, expected.boughtLosses, 2, "purchased losses preserved");
    }

    function test_positiveProjectionReconstructsAndDoesNotAccumulateTwice() public {
        _positive();
        ProjectionState memory before = _state();
        _checkpoint();
        _checkpoint();
        _assertStateNear(before);
        _assertReconstruction(1000e18, 1000e18);
        _reconcile(2020e18);
        _assertTrackersCleared();
        _assertReconstruction(a.jrtBaseNav(), a.srtBaseNav());
    }

    function test_JuniorMirroredProjectionIsNotItsLiveNav() public {
        _positive();
        uint256 projected = uint256(a.srtPnLProjected());
        assertEq(a.jrtBaseNav(), 1000e18 - projected, "Junior funds Senior in storage");
        (uint256 juniorLive,,) = a.totalAssets();
        assertEq(juniorLive, IProjectionTrackers(address(a)).jrtNavProjected(), "live view uses projected Junior");
        assertGt(juniorLive, a.jrtBaseNav(), "underlying live gain differs from mirrored debit");
        if (_isMtm()) {
            assertEq(juniorLive - a.jrtBaseNav(), 100e18, "Junior live NAV includes underlying gain");
        }
        _assertReconstruction(1000e18, 1000e18);
    }

    function test_depositPurchasesAreNotUnwoundAsExtraProjection() public {
        _positive();
        ProjectionState memory before = _state();
        uint256 deposit = before.senior;
        _deposit(0, deposit);
        ProjectionState memory afterDeposit = _state();
        assertEq(afterDeposit.projected, before.projected, "deposit does not create projected yield");
        if (!_conservative()) {
            assertEq(afterDeposit.bought, before.projected, "deposit purchases one existing projection fraction");
        }
        _assertReconstruction(1000e18, 1000e18 + deposit);
        _reconcile(settled + 1); // A changed settled observation triggers true-up.
        _assertTrackersCleared();
        assertApproxEqAbs(a.srtBaseNav(), 1000e18 + deposit, 1, "purchased projection is deposited principal");
        assertApproxEqAbs(a.jrtBaseNav(), 1000e18, 1, "no extra Junior reimbursement for purchase");
    }

    function test_paidProjectionIsUnwoundOnlyOnce() public {
        _positive();
        ProjectionState memory before = _state();
        uint256 out = _conservative() ? 500e18 : before.senior / 2;
        _exit(0, out);
        ProjectionState memory afterExit = _state();
        if (_conservative()) {
            assertLt(afterExit.projected, before.projected, "exiting projection forfeited");
            _assertReconstruction(1000e18, 500e18);
        } else {
            uint256 paid = uint256(before.projected) * out / before.senior;
            assertEq(afterExit.paid, paid, "only exiter projection paid");
            assertEq(afterExit.projected, before.projected, "paid portion remains in epoch tracker");
            _assertReconstruction(1000e18 - paid, 1000e18 - out + paid);
            _deposit(0, out);
            _assertStateNear(before);
            _assertReconstruction(1000e18, 1000e18);
        }
    }

    function test_lossReconciliationClearsProjection() public {
        _positive();
        _reconcile(1900e18);
        _assertTrackersCleared();
        _assertReconstruction(a.jrtBaseNav(), a.srtBaseNav());
    }

    function _configureFees(bool reserveFee, bool underwriterFee) internal {
        if (reserveFee) {
            a.setReserveBps(0.1e18);
        }
        if (underwriterFee) {
            a.setUnderwriterFeeBps(0.2e18);
        }
        _assertConservation("fee configuration");
    }

    function test_feeProjectionReconstructsAndBooksOnlyAtSettlement() public {
        for (uint256 mode = 1; mode <= 3; ++mode) {
            uint256 snapshot = vm.snapshotState();
            bool reserveFee = mode != 2;
            bool underwriterFee = mode != 1;
            _configureFees(reserveFee, underwriterFee);
            _positive();
            assertEq(a.reserveNav(), 0, "expected performance fee is not booked reserve");
            assertEq(a.underwriterFeeNav(), 0, "expected underwriter fee is not booked liability");
            _assertReconstruction(1000e18, 1000e18);
            _reconcile(2100e18);
            _assertTrackersCleared();
            // 100 realized gain, 50% Senior capital, 50% participation = 25 gross Senior gain.
            uint256 reserveFeeExpected = reserveFee ? 10e18 : 0;
            uint256 underwriterFeeExpected = underwriterFee ? 2.5e18 : 0;
            assertEq(a.reserveNav(), reserveFeeExpected, "performance fee booked once");
            assertEq(a.underwriterFeeNav(), underwriterFeeExpected, "20% fee on 50% risk premium");
            assertEq(a.srtBaseNav(), 1025e18 - underwriterFeeExpected, "Senior net realized allocation");
            assertEq(a.jrtBaseNav(), 1075e18 - reserveFeeExpected, "Junior residual realized allocation");
            _assertReconstruction(1075e18 - reserveFeeExpected, 1025e18 - underwriterFeeExpected);
            _checkpoint();
            assertEq(a.reserveNav(), reserveFeeExpected, "repeat checkpoint does not rebook reserve fee");
            assertEq(a.underwriterFeeNav(), underwriterFeeExpected, "repeat checkpoint does not rebook underwriter fee");
            assertTrue(vm.revertToState(snapshot));
        }
    }

    function _assertValuationReconstruction(uint256 juniorPrincipal, uint256 seniorPrincipal) internal view {
        ProjectionState memory s = _state();
        uint256 credit = IProjectionTrackers(address(a)).srtInsuranceFundNav();
        int256 embedded = s.projected - int256(s.paid);
        assertEq(int256(s.senior) - embedded, int256(seniorPrincipal + credit), "unwind retains existing valuation credit");
        assertEq(int256(s.junior) + embedded, int256(juniorPrincipal), "unwind restores Junior before valuation");

        // No mid-depeg deposits in this scenario: protect original principal, retaining booked
        // credit and using at most Junior's remaining capital above its one-asset floor.
        uint256 target = seniorPrincipal * 1e18 / a.valuationPrice();
        uint256 seniorWithCredit = seniorPrincipal + credit;
        uint256 needed = target > seniorWithCredit ? target - seniorWithCredit : 0;
        uint256 available = juniorPrincipal > 1e18 ? juniorPrincipal - 1e18 : 0;
        uint256 juniorTopUp = needed < available ? needed : available;
        (uint256 junior, uint256 senior, uint256 reserve) = a.totalAssetsSettled();
        assertEq(junior, juniorPrincipal - juniorTopUp, "effective Junior after projection unwind");
        assertEq(senior, seniorWithCredit + juniorTopUp, "effective Senior retains pro-rata booked insurance");
        assertEq(reserve, a.reserveNav(), "settled reconstruction preserves booked reserve");
        (,, uint256 combinedJunior, uint256 combinedSenior) = a.totalAssetsLiveAndSettled();
        assertEq(combinedJunior, junior, "combined valuation Junior reconstruction");
        assertEq(combinedSenior, senior, "combined valuation Senior reconstruction");
        _assertConservation("valuation and fee reconstruction");
    }

    function test_valuationCreditReconstructionWithBookedFeesAndFunding() public {
        _configureFees(true, true);
        _reconcile(2100e18);
        uint256 juniorPrincipal = a.jrtBaseNav();
        uint256 seniorPrincipal = a.srtBaseNav();
        uint256 reserve = a.reserveNav();
        uint256 fee = a.underwriterFeeNav();
        assertGt(reserve, 0, "nonzero booked reserve");
        assertGt(fee, 0, "nonzero booked underwriter liability");
        vm.warp(block.timestamp + 6 hours);
        if (_isMtm()) { live = settled + 100e18; }
        _checkpoint();
        assertGt(a.srtPnLProjected(), 0, "existing projection before valuation credit");
        _assertReconstruction(juniorPrincipal, seniorPrincipal);
        _price(0.4e18);
        assertGt(IProjectionTrackers(address(a)).srtInsuranceFundNav(), 0, "valuation credit exercised");
        _assertValuationReconstruction(juniorPrincipal, seniorPrincipal);
        _fund(a.insuranceAmount());
        _assertValuationReconstruction(juniorPrincipal, seniorPrincipal);
        _price(0.6e18);
        _assertValuationReconstruction(juniorPrincipal, seniorPrincipal);
        _price(0.4e18);
        _assertValuationReconstruction(juniorPrincipal, seniorPrincipal);
        _price(1e18);
        assertEq(IProjectionTrackers(address(a)).srtInsuranceFundNav(), 0, "repeg clears valuation credit");
        _assertReconstruction(juniorPrincipal, seniorPrincipal);
        assertEq(a.reserveNav(), reserve, "price path does not spend reserve");
        assertEq(a.underwriterFeeNav(), fee, "price path does not rebook accrued fees");
    }

    function test_feeBearingPurchaseAndExitMatchSettlementControl() public {
        _configureFees(true, true);
        _positive();
        uint256 snapshot = vm.snapshotState();
        _exit(0, 100e18);
        _state();
        _reconcile(settled + 100e18);
        uint256 seniorControl = a.srtBaseNav();
        uint256 juniorControl = a.jrtBaseNav();
        uint256 reserveControl = a.reserveNav();
        uint256 feeControl = a.underwriterFeeNav();
        if (_conservative()) {
            // No purchased/paid tracker exists in conservative mode. Check the forfeiture and
            // fee-bearing settlement directly instead of replaying an identical control path.
            assertGt(reserveControl, 0, "reserve fee booked after conservative exit");
            assertGt(feeControl, 0, "underwriter fee booked after conservative exit");
            _assertTrackersCleared();
            _assertConservation("conservative exit fee settlement");
            return;
        }
        assertTrue(vm.revertToState(snapshot));
        ProjectionState memory before = _state();
        _deposit(0, before.senior);
        _exit(0, before.senior);
        _assertStateNear(before);
        _exit(0, 100e18);
        _state();
        _reconcile(settled + 100e18);
        _assertTrackersCleared();
        assertApproxEqAbs(a.srtBaseNav(), seniorControl, 2, "purchased/paid projection does not duplicate Senior yield");
        assertApproxEqAbs(a.jrtBaseNav(), juniorControl, 2, "no duplicate charge to Junior");
        assertEq(a.reserveNav(), reserveControl, "reserve fee matches control");
        assertApproxEqAbs(a.underwriterFeeNav(), feeControl, 2, "underwriter fee matches control");
    }

    function testFuzz_depositsAndLiveRoundTripsPreserveAllocation(uint96 rawAmount) public {
        _positive();
        uint256 amount = bound(uint256(rawAmount), 1e12, 2000e18);
        if (_conservative()) {
            // A conservative exit forfeits projection: do not assert live round-trip neutrality.
            _deposit(0, amount);
            _assertReconstruction(1000e18, 1000e18 + amount);
            return;
        }
        ProjectionState memory before = _state();
        uint256 snapshot = vm.snapshotState();
        _reconcile(settled + 10e18);
        uint256 seniorControl = a.srtBaseNav();
        uint256 juniorControl = a.jrtBaseNav();
        assertTrue(vm.revertToState(snapshot));
        _deposit(0, amount);
        _state();
        _exit(0, amount);
        _assertStateNear(before);
        _reconcile(settled + 10e18);
        _assertTrackersCleared();
        assertApproxEqAbs(a.srtBaseNav(), seniorControl, 2, "same Senior settlement as control");
        assertApproxEqAbs(a.jrtBaseNav(), juniorControl, 2, "same Junior settlement as control");
    }
}

abstract contract MTMProjectionReconstructionBase is ProjectionReconstructionBase {
    function _isMtm() internal pure override returns (bool) { return true; }

    function test_negativeProjectionWithBookedFeesAndValuationCredit() public {
        _configureFees(true, true);
        _reconcile(2100e18);
        uint256 juniorPrincipal = a.jrtBaseNav();
        uint256 seniorPrincipal = a.srtBaseNav();
        uint256 reserve = a.reserveNav();
        uint256 fee = a.underwriterFeeNav();
        a.setFloorRate(0.01e18);
        vm.warp(block.timestamp + 6 hours);
        live = settled - 20e18;
        _checkpoint();
        assertLt(a.srtPnLProjected(), 0, "negative projection with booked fees");
        _assertReconstruction(juniorPrincipal, seniorPrincipal);
        _price(0.4e18);
        assertGt(IProjectionTrackers(address(a)).srtInsuranceFundNav(), 0, "credit coexists with negative projection");
        _assertValuationReconstruction(juniorPrincipal, seniorPrincipal);
        live = settled;
        _checkpoint();
        assertEq(a.srtPnLProjected(), 0, "recovery restores temporary Senior loss");
        _assertValuationReconstruction(juniorPrincipal, seniorPrincipal);
        assertEq(a.reserveNav(), reserve, "temporary loss does not settle reserve fees");
        assertEq(a.underwriterFeeNav(), fee, "temporary loss preserves booked underwriter fees");
        _price(1e18);
        _assertReconstruction(juniorPrincipal, seniorPrincipal);
    }

    function _negative() internal {
        a.setFloorRate(0.01e18);
        vm.warp(block.timestamp + 1 hours);
        live = 1980e18;
        _checkpoint();
        assertEq(a.srtPnLProjected(), -5e18);
        assertEq(a.srtBaseNav(), 995e18);
        assertEq(a.jrtBaseNav(), 1005e18, "stored Junior mirrors Senior loss");
        assertEq(IProjectionTrackers(address(a)).jrtNavProjected(), 985e18, "Junior live NAV bears its loss");
        _assertReconstruction(1000e18, 1000e18);
    }

    function test_negativeProjectionRecoveryAndPositiveTransition() public {
        _negative();
        _checkpoint();
        assertEq(a.srtPnLProjected(), -5e18, "same loss is not charged twice");
        live = 2000e18;
        _checkpoint();
        assertEq(a.srtPnLProjected(), 0, "temporary loss fully recovered");
        _assertReconstruction(1000e18, 1000e18);
        live = 2040e18;
        _checkpoint();
        assertEq(a.srtPnLProjected(), 10e18);
        _assertReconstruction(1000e18, 1000e18);
        live = 1980e18;
        _checkpoint();
        assertEq(a.srtPnLProjected(), -5e18, "positive-to-negative transition");
        _assertReconstruction(1000e18, 1000e18);
        _reconcile(2010e18);
        _assertTrackersCleared();
        assertGt(a.srtBaseNav(), 1000e18, "positive settled epoch does not retain temporary loss");
    }

    function test_negativeExitRetainsOnlyRemainingSeniorRecovery() public {
        _negative();
        _exit(0, 497.5e18);
        assertEq(a.srtPnLProjected(), -2.5e18, "exiter's loss finalized");
        _assertReconstruction(1002.5e18, 500e18);
        live = settled; // Full strategy recovery, adjusted for the actual cash outflow.
        _checkpoint();
        assertEq(a.srtPnLProjected(), 0);
        assertEq(a.srtBaseNav(), 500e18, "remaining Senior recovers its own loss only");
        assertEq(a.jrtBaseNav(), 1002.5e18, "finalized exit loss benefits Junior on recovery");
        _assertReconstruction(1002.5e18, 500e18);
    }

    function testFuzz_signedMarksReconstructOriginalAllocation(int96 rawDelta) public {
        a.setFloorRate(0.01e18);
        vm.warp(block.timestamp + 1 hours);
        // Stay within the floor and Junior headroom to isolate proportional signed projection.
        int256 delta = bound(int256(rawDelta), -39e18, 200e18);
        live = uint256(int256(2000e18) + delta);
        _checkpoint();
        assertEq(a.srtPnLProjected(), delta / 4, "50% participation on 50% Senior capital");
        _assertReconstruction(1000e18, 1000e18);
        _checkpoint();
        assertEq(a.srtPnLProjected(), delta / 4, "repeated observation does not accumulate");
        live = 2000e18;
        _checkpoint();
        assertEq(a.srtPnLProjected(), 0, "recovery clears either sign");
        _assertReconstruction(1000e18, 1000e18);
    }

    function test_oppositeSignPurchasesDoNotCreatePaidProjection() public {
        _negative();
        _deposit(0, 995e18);
        ProjectionState memory boughtDip = _state();
        if (!_conservative()) {
            assertEq(boughtDip.bought, -5e18);
            assertEq(boughtDip.boughtLosses, 5e18);
        }
        _assertReconstruction(1000e18, 1995e18);
        live = 3035e18;
        _checkpoint();
        assertEq(a.srtPnLProjected(), 10e18);
        _assertReconstruction(1000e18, 1995e18);
        if (!_conservative()) {
            ProjectionState memory before = _state();
            uint256 snapshot = vm.snapshotState();
            _reconcile(settled + 1);
            uint256 juniorControl = a.jrtBaseNav();
            uint256 seniorControl = a.srtBaseNav();
            assertTrue(vm.revertToState(snapshot));
            _deposit(0, before.senior);
            ProjectionState memory mixed = _state();
            assertEq(mixed.bought, 0, "net purchases offset but gross purchases remain");
            assertEq(mixed.boughtLosses, 5e18, "purchased loss not erased by gain purchase");
            _exit(0, before.senior);
            _assertStateNear(before);
            _reconcile(settled + 1);
            _assertTrackersCleared();
            assertApproxEqAbs(a.jrtBaseNav(), juniorControl, 2, "no phantom Junior charge");
            assertApproxEqAbs(a.srtBaseNav(), seniorControl, 2, "no phantom Senior gain");
        }
    }
}

contract DYSProjectionReconstructionTest is ProjectionReconstructionBase {
    function _implementation() internal override returns (address) {
        return address(new DYSAccounting(18, false, true, false, true, true));
    }
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return true; }
}

contract DYSLiveProjectionReconstructionTest is ProjectionReconstructionBase {
    function _implementation() internal override returns (address) {
        return address(new DYSAccounting(18, false, true, false, true, false));
    }
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return false; }
}

contract MTMProjectionReconstructionTest is MTMProjectionReconstructionBase {
    function _implementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, true, true));
    }
    function _conservative() internal pure override returns (bool) { return true; }
}

contract MTMLiveProjectionReconstructionTest is MTMProjectionReconstructionBase {
    function _implementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, false, true));
    }
    function _conservative() internal pure override returns (bool) { return false; }
}
