// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {SymbioticCoverageStackBase} from "../PoC/Cyfrin/FundedClaimReservedTwice.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice INS-01: real Tranche/CDO/accounting/strategy/middleware/oracle/vault lifecycle.
/// @dev External strategy vault and Symbiotic adapter are mocks. Swaps and manual collateral
///      returns are operational actions: funding/return confirmation does not prove a real swap/transfer.
abstract contract InsuranceClaimLifecycleBase is SymbioticCoverageStackBase {
    function setUp() public override {
        super.setUp();
        cdo.setValuationKeeper(address(this));
    }
    function _check() internal view {
        assertEq(accounting.jrtBaseNav() + accounting.srtBaseNav() + accounting.reserveNav()
            + accounting.underwriterFeeNav(), accounting.nav() + accounting.insuranceAmount());
        assertEq(middleware.slashedClaimBase(address(cdo)), accounting.insuranceAmount(), "allocated backing matches live claim");
        assertEq(vault.fundedCoverage(), usdc.balanceOf(address(vault)), "tracked funding matches tokens");
        assertEq(adapter.slashable() + _totalSlashed(), STAKE, "cumulative slash cannot be restored by bookkeeping");
    }
    function _need() internal view returns (uint256) {
        return Math.ceilDiv(Math.mulDiv(accounting.insuranceAmount(), accounting.valuationPrice(), 1e18, Math.Rounding.Ceil), 1e12);
    }
    function _price(uint128 price) internal {
        cdo.setValuationPrice(price);
        _check();
    }
    function _fund(uint256 amount) internal {
        uint256 claim = accounting.insuranceAmount();
        uint256 nav = accounting.nav();
        usdc.mint(multisig, amount);
        vm.startPrank(multisig);
        usdc.approve(address(cdo), amount);
        cdo.fundInsuranceClaim(address(usdc), amount);
        vm.stopPrank();
        assertEq(_pending(), 0, "each funding call finalizes the whole pending batch");
        assertEq(accounting.insuranceAmount(), claim);
        assertEq(accounting.nav(), nav, "funding is not strategy capital");
        _check();
    }
    function _exit(address user, uint256 shares) internal {
        _keeperSync(); // Settle any post-exit strategy rounding before sizing the next claim slice.
        uint256 claim = accounting.insuranceAmount();
        uint256 held = vault.fundedCoverage();
        uint256 received = usdc.balanceOf(user);
        uint256 stake = adapter.slashable();
        vm.prank(user);
        srt.redeem(address(susde), shares, user, user);
        uint256 consumed = claim - accounting.insuranceAmount();
        assertGt(consumed, 0);
        uint256 payout = consumed * accounting.valuationPrice() / 1e18 / 1e12;
        assertEq(usdc.balanceOf(user) - received, payout);
        assertEq(held - vault.fundedCoverage(), payout);
        assertEq(adapter.slashable(), stake, "exit consumes backing rather than allocating again");
        _check();
    }
    function _rejectSurplusOverdraw() internal {
        uint256 surplus = vault.surplusCoverage();
        vm.expectRevert(abi.encodeWithSignature("InsufficientCoverage(uint256,uint256)", surplus + 1, surplus));
        vault.withdrawSurplus(surplus + 1, multisig);
        _check();
    }

    function test_claimSlashFundMultipleExitsAndRecovery() public {
        _price(0.88e18);
        assertGt(_pending(), 0);
        assertEq(_pending(), _totalSlashed());
        _fund(_need());
        _rejectSurplusOverdraw();
        _exit(bob, srt.balanceOf(bob) / 3);
        _exit(carol, srt.balanceOf(carol) / 4);
        _exit(bob, srt.balanceOf(bob) / 2);
        _rejectSurplusOverdraw();
        _price(1e18);
        assertEq(accounting.insuranceAmount(), 0);
        uint256 surplus = vault.surplusCoverage();
        assertGt(surplus, 0);
        uint256 received = usdc.balanceOf(multisig);
        vault.withdrawSurplus(surplus, multisig);
        assertEq(usdc.balanceOf(multisig) - received, surplus);
        assertEq(vault.fundedCoverage(), 0);
        _check();
    }

    function test_recoveryBeforeFundingReusesPendingOnRedip() public {
        _price(0.88e18);
        uint256 pending = _pending();
        uint256 slashed = _totalSlashed();
        for (uint256 i; i < 3; ++i) {
            _price(0.95e18);
            assertEq(accounting.insuranceAmount(), 0);
            assertGe(_pending(), pending);
            assertLe(_pending() - pending, 1);
            assertEq(vault.surplusCoverage(), 0, "pending collateral is not vault cash");
            _price(0.88e18);
            // Collateral conversion floors can require a single extra collateral atom.
            assertLe(_totalSlashed() - slashed, 1);
        }
        _fund(_need());
        _exit(carol, srt.balanceOf(carol) / 4);
    }

    function test_recoveryThenLateFundingBecomesWithdrawableSurplus() public {
        _price(0.88e18);
        uint256 amount = _need();
        _price(1e18);
        _fund(amount);
        assertEq(vault.surplusCoverage(), amount);
        vault.withdrawSurplus(amount / 2, multisig);
        assertEq(vault.surplusCoverage(), amount - amount / 2);
        _check();
    }

    function test_partialFundingAndSwapShortfallDoNotReuseConsumedBatch() public {
        _price(0.88e18);
        uint256 fullFunding = _need();
        uint256 slashed = _totalSlashed();
        _fund(fullFunding / 10); // Represents poor swap proceeds; batch is nevertheless consumed.
        _rejectSurplusOverdraw();
        uint256 shares = srt.balanceOf(bob) / 2;
        uint256 claim = accounting.insuranceAmount();
        uint256 held = vault.fundedCoverage();
        vm.prank(bob);
        vm.expectPartialRevert(bytes4(keccak256("InsufficientCoverage(uint256,uint256)")));
        srt.redeem(address(susde), shares, bob, bob);
        assertEq(accounting.insuranceAmount(), claim);
        assertEq(vault.fundedCoverage(), held);
        assertEq(srt.balanceOf(bob), SRT_DEPOSIT / 2);
        _keeperSync();
        assertEq(_totalSlashed(), slashed, "funding deficit alone does not create a second claim");
        _price(0.95e18);
        _price(0.88e18);
        assertGt(_totalSlashed(), slashed, "only the funded fraction can be reused after batch finalization");
        slashed = _totalSlashed();
        _price(0.95e18);
        _price(0.88e18);
        assertLe(_totalSlashed() - slashed, 1, "funded surplus and the new pending batch are reused together");
        _fund(_need() - vault.fundedCoverage());
        _exit(bob, shares);
    }

    function test_furtherLossBeforeFundingOnlySlashesIncrement() public {
        _price(0.88e18);
        uint256 claim = accounting.insuranceAmount();
        uint256 pending = _pending();
        uint256 slashed = _totalSlashed();
        _strategyLoss(10_000e18);
        _keeperSync();
        assertGt(accounting.insuranceAmount(), claim);
        assertApproxEqAbs(accounting.insuranceAmount() - claim, 10_000e18, 10, "additional loss replaces consumed Junior backing");
        (uint256 collateralPrice, uint256 decimals) = oracle.getPrice(address(unibtc));
        uint256 expectedSlash = Math.mulDiv(accounting.insuranceAmount() - claim,
            uint256(0.88e18) * 10 ** (8 + decimals), collateralPrice * 1e36);
        assertApproxEqAbs(_totalSlashed() - slashed, expectedSlash, 1, "slash only the incremental shortfall");
        assertGt(_pending(), pending);
        assertEq(_pending() - pending, _totalSlashed() - slashed);
        slashed = _totalSlashed();
        claim = accounting.insuranceAmount();
        for (uint256 i; i < 3; ++i) { _keeperSync(); }
        assertEq(accounting.insuranceAmount(), claim);
        assertEq(_totalSlashed(), slashed);
        _fund(_need());
        _exit(bob, srt.balanceOf(bob) / 3);
    }

    function test_fundedSurplusReuseDoesNotAllocateTwice() public {
        _price(0.88e18);
        _fund(_need());
        uint256 slashed = _totalSlashed();
        uint256 funding = vault.fundedCoverage();
        for (uint256 i; i < 3; ++i) {
            _price(0.95e18);
            assertEq(vault.surplusCoverage(), funding);
            _price(0.88e18);
            assertEq(_totalSlashed(), slashed);
            assertEq(vault.fundedCoverage(), funding);
            _rejectSurplusOverdraw();
        }
        _exit(bob, srt.balanceOf(bob) / 3);
    }

    function test_partialCollateralReturnPreservesLiveClaimBacking() public {
        _price(0.88e18);
        uint256 pending = _pending();
        uint256 slashed = _totalSlashed();
        _price(0.89e18);
        assertGt(accounting.insuranceAmount(), 0, "partial recovery leaves a live claim");
        (uint256 collateralPrice, uint256 decimals) = oracle.getPrice(address(unibtc));
        uint256 required = Math.mulDiv(accounting.insuranceAmount(), uint256(0.89e18) * 10 ** (8 + decimals),
            collateralPrice * 1e36, Math.Rounding.Ceil);
        uint256 surplus = pending - required;
        assertGt(surplus, 0);
        vm.expectRevert(bytes4(keccak256("InvalidReturnedAmount()")));
        middleware.confirmSlashedCollateralReturned(address(cdo), surplus + 1);
        middleware.confirmSlashedCollateralReturned(address(cdo), surplus / 2);
        assertEq(_pending(), pending - surplus / 2);
        middleware.confirmSlashedCollateralReturned(address(cdo), surplus - surplus / 2);
        assertEq(_pending(), required);
        vm.expectRevert(bytes4(keccak256("InvalidReturnedAmount()")));
        middleware.confirmSlashedCollateralReturned(address(cdo), 1);
        assertEq(_totalSlashed(), slashed, "return does not rewrite historical slashes");
        _check();
        _price(0.88e18);
        assertGt(_totalSlashed(), slashed, "returned proceeds cannot fund the next dip");
        _fund(_need());
        _exit(carol, srt.balanceOf(carol) / 4);
    }

    function test_unprivilegedCallerCannotReleaseOrConfirmBacking() public {
        _price(0.88e18);
        uint256 amount = _need();
        uint256 pending = _pending();
        _price(0.95e18);
        vm.prank(bob);
        vm.expectRevert();
        middleware.confirmSlashedCollateralReturned(address(cdo), pending);
        vm.prank(bob);
        vm.expectRevert();
        middleware.confirmInsuranceClaimFunding(address(cdo), amount);
        assertEq(_pending(), pending);
        _fund(amount);
        vm.prank(bob);
        vm.expectRevert();
        vault.withdrawSurplus(amount, bob);
        assertEq(vault.fundedCoverage(), amount);
        _check();
    }
}

contract DYSInsuranceClaimLifecycleTest is InsuranceClaimLifecycleBase {
    function _accountingImplementation() internal override returns (address) {
        return address(new DYSAccounting(18, false, false, false, true, false));
    }
}
contract MTMInsuranceClaimLifecycleTest is InsuranceClaimLifecycleBase {
    function _accountingImplementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, false, true));
    }
}
