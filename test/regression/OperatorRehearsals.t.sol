// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {SymbioticCoverageStackBase} from "../PoC/Cyfrin/FundedClaimReservedTwice.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice OPS-01: paused, interruptible settlement with real middleware and vault.
/// @dev Swapped USDC is minted as an external input; no live swap or Safe infrastructure is simulated.
abstract contract OperatorRehearsalsBase is SymbioticCoverageStackBase {
    event DepositsStateChanged(address indexed tranche, bool enabled);
    event WithdrawalsStateChanged(address indexed tranche, bool enabled);
    event ValuationPriceChanged(uint256 price);
    event InsuranceClaimFunded(address token, uint256 amount, uint256 baseAssets);
    event InsuranceClaimWrittenDown(uint256 amount);

    function _check() internal view {
        assertEq(accounting.jrtBaseNav() + accounting.srtBaseNav() + accounting.reserveNav()
            + accounting.underwriterFeeNav(), accounting.nav() + accounting.insuranceAmount());
        assertEq(middleware.slashedClaimBase(address(cdo)), accounting.insuranceAmount());
        assertEq(vault.fundedCoverage(), usdc.balanceOf(address(vault)));
    }
    function _pause() internal {
        vm.expectEmit(true, false, false, true, address(cdo));
        emit DepositsStateChanged(address(srt), false);
        vm.expectEmit(true, false, false, true, address(cdo));
        emit WithdrawalsStateChanged(address(srt), false);
        cdo.setActionStates(address(srt), false, false);
        cdo.setActionStates(address(jrt), false, false);
    }
    function _paused() internal view {
        (bool jd, bool jw) = cdo.actionsJrt();
        (bool sd, bool sw) = cdo.actionsSrt();
        assertFalse(jd || jw || sd || sw, "interrupted workflow stays paused");
        assertEq(srt.maxRedeem(bob), 0);
        assertEq(jrt.maxDeposit(alice), 0);
        _check();
    }
    function _fund(uint256 amount) internal {
        usdc.mint(multisig, amount);
        vm.startPrank(multisig);
        usdc.approve(address(cdo), amount);
        vm.expectEmit(false, false, false, true, address(cdo));
        emit InsuranceClaimFunded(address(usdc), amount, amount * 1e12 * 1e18 / accounting.valuationPrice());
        cdo.fundInsuranceClaim(address(usdc), amount);
        vm.stopPrank();
        assertEq(_pending(), 0, "funding finalizes pending batch");
        _check();
    }
    function _reopenAndExit() internal {
        vm.expectEmit(true, false, false, true, address(cdo));
        emit WithdrawalsStateChanged(address(srt), true);
        cdo.setActionStates(address(srt), false, true);
        uint256 received = usdc.balanceOf(bob);
        uint256 shares = srt.balanceOf(bob) / 10;
        vm.prank(bob);
        srt.redeem(address(susde), shares, bob, bob);
        assertGt(usdc.balanceOf(bob), received);
        _check();
    }
    function test_ops_permissionsRejectWrongOperatorBeforeEffects() public {
        cdo.setValuationKeeper(keeper);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", alice, PAUSER_ROLE));
        cdo.setActionStates(address(0), false, false);
        vm.expectRevert("ValuationKeeperOnly");
        cdo.setValuationPrice(0.88e18);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", alice, RESERVE_MANAGER_ROLE));
        cdo.fundInsuranceClaim(address(usdc), 1e6);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", alice, RESERVE_MANAGER_ROLE));
        cdo.writeDownInsuranceClaim(1e18);
        vm.stopPrank();
        assertEq(accounting.valuationPrice(), 1e18);
        assertEq(accounting.insuranceAmount(), 0);
        assertEq(_totalSlashed(), 0);
        _check();
    }
    function test_ops_pauseValuationInterruptedFundingThenReopen() public {
        _pause();
        cdo.setValuationKeeper(keeper);
        vm.expectEmit(false, false, false, true, address(accounting));
        emit ValuationPriceChanged(0.88e18);
        vm.prank(keeper);
        cdo.setValuationPrice(0.88e18);
        assertGt(accounting.insuranceAmount(), 0);
        uint256 claim = accounting.insuranceAmount();
        uint256 pending = _pending();
        uint256 slash = _totalSlashed();
        _paused();
        // An interrupted workflow leaves a booked claim but no vault liquidity.
        vm.warp(block.timestamp + 1 hours);
        vm.prank(multisig);
        vm.expectRevert(); // Missing approval/balance: funding must roll back all bookkeeping.
        cdo.fundInsuranceClaim(address(usdc), 1e6);
        assertEq(accounting.insuranceAmount(), claim);
        assertEq(_pending(), pending);
        assertEq(vault.fundedCoverage(), 0);
        _paused();
        // Reopening is permissioned, not automatically guarded by funding readiness.
        cdo.setActionStates(address(srt), false, true);
        uint256 shares = srt.balanceOf(bob) / 10;
        vm.prank(bob);
        vm.expectPartialRevert(bytes4(keccak256("InsufficientCoverage(uint256,uint256)")));
        srt.redeem(address(susde), shares, bob, bob);
        assertEq(accounting.insuranceAmount(), claim);
        assertEq(_totalSlashed(), slash);
        cdo.setActionStates(address(srt), false, false);
        _fund(Math.ceilDiv(claim * 88 / 100, 1e12));
        _paused(); // Funding never reopens actions.
        _reopenAndExit();
    }
    function test_ops_recoveryDoesNotReopenActionsUntilOperatorResumes() public {
        _pause();
        cdo.setValuationKeeper(keeper);
        vm.prank(keeper);
        cdo.setValuationPrice(0.88e18);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(keeper);
        cdo.setValuationPrice(1e18);
        assertEq(accounting.insuranceAmount(), 0);
        _paused();
        cdo.setActionStates(address(0), true, true);
        uint256 juniorShares = jrt.balanceOf(alice);
        uint256 seniorShares = srt.balanceOf(bob);
        _deposit(jrt, alice, 100e18);
        _deposit(srt, bob, 100e18);
        assertGt(jrt.balanceOf(alice), juniorShares);
        assertGt(srt.balanceOf(bob), seniorShares);
        _check();
    }
    function test_ops_partialFundingInterruptedWriteDownAndRetry() public {
        _pause();
        _bookSeniorBoundLoss(1000e18);
        uint256 claim = accounting.insuranceAmount();
        _fund(Math.ceilDiv(claim, 1e12) / 2);
        _paused();
        uint256 gap = claim - vault.fundedCoverage() * 1e12;
        vm.prank(multisig);
        vm.expectRevert("ExceedsMaxPrincipalLoss");
        cdo.writeDownInsuranceClaim(gap - 1);
        assertEq(accounting.insuranceAmount(), claim);
        _paused();
        // Resume later with extra proceeds; size against current funding, not the old quote.
        vm.warp(block.timestamp + 1 hours);
        _fund(100e6);
        uint256 expectedLoss = claim - vault.fundedCoverage() * 1e12;
        vm.expectEmit(false, false, false, true, address(accounting));
        emit InsuranceClaimWrittenDown(expectedLoss);
        vm.prank(multisig);
        assertEq(cdo.writeDownInsuranceClaim(gap), expectedLoss);
        _paused();
        vm.prank(multisig);
        assertEq(cdo.writeDownInsuranceClaim(0), 0, "retry after success is a no-op");
        _reopenAndExit();
    }
}
contract DYSOperatorRehearsalsTest is OperatorRehearsalsBase {
    function _accountingImplementation() internal override returns (address) {
        return address(new DYSAccounting(18, false, false, false, true, false));
    }
}
contract MTMOperatorRehearsalsTest is OperatorRehearsalsBase {
    function _accountingImplementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, false, true));
    }
}
