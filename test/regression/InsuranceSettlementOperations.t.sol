// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {SymbioticCoverageStackBase} from "../PoC/Cyfrin/FundedClaimReservedTwice.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice INS-02: execute write-downs through the CDO using current six-decimal vault funding.
abstract contract InsuranceSettlementOperationsBase is SymbioticCoverageStackBase {
    function _identity() internal view {
        assertEq(accounting.jrtBaseNav() + accounting.srtBaseNav() + accounting.reserveNav()
            + accounting.underwriterFeeNav(), accounting.nav() + accounting.insuranceAmount());
        assertEq(middleware.slashedClaimBase(address(cdo)), accounting.insuranceAmount());
        assertEq(vault.fundedCoverage(), usdc.balanceOf(address(vault)));
    }
    function _fund(uint256 amount) internal {
        usdc.mint(multisig, amount);
        vm.startPrank(multisig);
        usdc.approve(address(cdo), amount);
        cdo.fundInsuranceClaim(address(usdc), amount);
        vm.stopPrank();
    }
    function _prepare() internal returns (uint256 gap) {
        _bookSeniorBoundLoss(1000e18);
        _fund(Math.ceilDiv(accounting.insuranceAmount(), 1e12) / 2);
        gap = accounting.insuranceAmount() - vault.fundedCoverage() * 1e12;
        assertGt(gap, 0);
        _identity();
    }
    function _write(uint256 limit) internal returns (uint256 loss) {
        vm.prank(multisig);
        loss = cdo.writeDownInsuranceClaim(limit);
        _identity();
    }
    function test_tightPrincipalLimitIsAtomicThenExactLimitEnablesExit() public {
        uint256 gap = _prepare();
        uint256 claim = accounting.insuranceAmount();
        uint256 senior = accounting.srtBaseNav();
        uint256 funding = vault.fundedCoverage();
        vm.prank(multisig);
        vm.expectRevert("ExceedsMaxPrincipalLoss");
        cdo.writeDownInsuranceClaim(gap - 1);
        assertEq(accounting.insuranceAmount(), claim);
        assertEq(accounting.srtBaseNav(), senior);
        assertEq(vault.fundedCoverage(), funding);
        _identity();
        assertEq(_write(gap), gap);
        assertEq(accounting.srtBaseNav(), senior - gap);
        assertEq(accounting.insuranceAmount(), funding * 1e12);
        assertEq(_write(0), 0, "repeat write-down is a no-op");
        uint256 cash = usdc.balanceOf(bob);
        uint256 shares = srt.balanceOf(bob) / 4;
        vm.prank(bob);
        srt.redeem(address(susde), shares, bob, bob);
        assertGt(usdc.balanceOf(bob), cash, "accepted write-down enables funded payout");
        _identity();
    }
    function test_fundingAfterQuoteReducesDynamicLoss() public {
        uint256 staleLimit = _prepare();
        _fund(100e6);
        uint256 expected = accounting.insuranceAmount() - vault.fundedCoverage() * 1e12;
        assertEq(_write(staleLimit), expected);
        assertEq(expected, staleLimit - 100e18);
    }
    function test_pendingGainIsCheckpointedBeforeSizing() public {
        uint256 staleLimit = _prepare();
        uint256 claim = accounting.insuranceAmount();
        uint256 nav = accounting.nav();
        usde.mint(address(susde), 100e18);
        assertEq(accounting.nav(), nav, "gain still uncheckpointed");
        uint256 loss = _write(staleLimit);
        assertApproxEqAbs(loss, staleLimit - 100e18, 10);
        assertGt(accounting.nav(), nav);
        assertEq(accounting.insuranceAmount(), vault.fundedCoverage() * 1e12);
        assertApproxEqAbs(claim - accounting.insuranceAmount(), loss + 100e18, 10);
    }
    function test_pendingLossExceedsOldLimitAndRollsBackCheckpoint() public {
        uint256 oldLimit = _prepare();
        uint256 nav = accounting.nav();
        uint256 claim = accounting.insuranceAmount();
        uint256 slash = _totalSlashed();
        _strategyLoss(100e18);
        vm.prank(multisig);
        vm.expectRevert("ExceedsMaxPrincipalLoss");
        cdo.writeDownInsuranceClaim(oldLimit);
        assertEq(accounting.nav(), nav);
        assertEq(accounting.insuranceAmount(), claim);
        assertEq(_totalSlashed(), slash, "failed limit rolls back slashing too");
        _identity();
        assertApproxEqAbs(_write(oldLimit + 101e18), oldLimit + 100e18, 10);
    }
    function test_totalWipeoutExplicitlyRevertsUntilDustIsRecapitalized() public {
        adapter.setSlashable(0);
        _strategyLoss(strategy.totalAssets());
        assertEq(strategy.totalAssets(), 0);
        uint256 nav = accounting.nav();
        vm.expectRevert("NavBelowMinimum");
        _keeperSync();
        assertEq(accounting.nav(), nav, "terminal failure is not successful settlement");
        assertEq(accounting.insuranceAmount(), 0);
        // At-par wipeout is outside the valuation-credit repair contract's remit.
        // An operator donation backs the protected Junior dust before retrying accounting.
        usde.mint(address(susde), 1e18 + 1);
        _keeperSync();
        assertEq(accounting.nav(), strategy.totalAssets());
        assertGe(accounting.jrtBaseNav(), 1e18);
        assertLe(accounting.srtBaseNav(), 1);
        assertEq(accounting.insuranceAmount(), 0);
        _identity();
        _keeperSync();
        _identity();
    }
}

contract DYSInsuranceSettlementOperationsTest is InsuranceSettlementOperationsBase {
    function _accountingImplementation() internal override returns (address) {
        return address(new DYSAccounting(18, false, false, false, true, false));
    }
}
contract MTMInsuranceSettlementOperationsTest is InsuranceSettlementOperationsBase {
    function _accountingImplementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, false, true));
    }
}
