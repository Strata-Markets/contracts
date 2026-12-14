// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {RoundTripStackBase} from "../PoC/Cyfrin/SeniorRoundTripProjection.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {StrataCDO} from "../../contracts/tranches/StrataCDO.sol";
import {IStrategy} from "../../contracts/tranches/interfaces/IStrategy.sol";
import {IStrataCDO} from "../../contracts/tranches/interfaces/IStrataCDO.sol";
import {ITranche} from "../../contracts/tranches/interfaces/ITranche.sol";
import {SharesCooldown} from "../../contracts/tranches/base/cooldown/SharesCooldown.sol";
import {ISharesCooldown} from "../../contracts/tranches/interfaces/cooldown/ISharesCooldown.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @dev Real settlement stack; mock only the new strategy quote to exercise route/amount/options inputs.
contract StrategyWithdrawalFeesTest is RoundTripStackBase {
    DYSAccounting accounting;

    function setUp() public {
        vm.warp(1_750_000_000);
        accounting = DYSAccounting(_deploy(address(new DYSAccounting(18, false, false, false, true, false)), 0, 0, 365 days));
        _deposit(jrt, alice, 1000e18);
        _deposit(srt, bob, 1000e18);
    }

    function _fee(uint256 assets, bytes memory options, uint256 feeBps) internal {
        vm.mockCall(address(strategy), abi.encodeCall(IStrategy.withdrawalFeeBps,
            (address(srt), address(token), assets, options)), abi.encode(feeBps));
    }

    function _identity() internal view {
        assertEq(accounting.jrtBaseNav() + accounting.srtBaseNav() + accounting.reserveNav() + accounting.underwriterFeeNav(),
            accounting.nav() + accounting.insuranceAmount());
        assertEq(token.balanceOf(address(strategy)), accounting.nav());
    }

    function _erc4626Mode() internal {
        vm.mockCall(address(cdo), abi.encodeWithSignature("calculateExitMode(address,address,uint256)"),
            abi.encode(IStrataCDO.TExitMode.ERC4626, uint256(0), uint32(0)));
        vm.mockCall(address(cdo), abi.encodeWithSignature("calculateExitMode(address,address)"),
            abi.encode(IStrataCDO.TExitMode.ERC4626, uint256(0), uint32(0)));
    }

    function _rejectFeeQueries() internal {
        vm.mockCallRevert(address(strategy), abi.encodeWithSelector(IStrategy.withdrawalFeeBps.selector), bytes("UnexpectedFeeQuery"));
    }

    function test_emptyOptionsKeepDefaultPreviewsMaximaAndRedeem() public {
        _erc4626Mode();
        _rejectFeeQueries();
        assertEq(srt.previewRedeem(100e18), 100e18);
        assertEq(srt.previewRedeem(address(token), 100e18), 100e18);
        assertEq(srt.previewRedeem(address(token), 100e18, bytes("")), 100e18);
        assertEq(srt.maxWithdraw(bob), 1000e18);
        assertEq(srt.maxWithdraw(address(token), bob), 1000e18);
        assertEq(srt.maxRedeem(bob), 1000e18);
        vm.prank(bob);
        assertEq(srt.redeem(100e18, bob, bob), 100e18);
        _identity();
    }

    function test_emptyOptionsKeepDefaultWithdraw() public {
        _erc4626Mode();
        _rejectFeeQueries();
        assertEq(srt.previewWithdraw(99e18), 99e18);
        assertEq(srt.previewWithdraw(address(token), 99e18), 99e18);
        assertEq(srt.previewWithdraw(address(token), 99e18, bytes("")), 99e18);
        vm.prank(bob);
        assertEq(srt.withdraw(99e18, bob, bob), 99e18);
        _identity();
    }

    function test_feeModeAddsStrategyFeeForRedeemAndWithdraw() public {
        cdo.setTwoStepConfigManager(address(this));
        cdo.setExitFees(0, 0.01e18);
        _fee(100e18, hex"01", 200);
        _fee(97e18, hex"01", 200);
        assertEq(srt.previewRedeem(address(token), 100e18, hex"01"), 97e18);
        assertEq(srt.previewWithdraw(address(token), 97e18, hex"01"), 100e18);
        uint256 snap = vm.snapshotState();
        vm.prank(bob);
        assertEq(srt.redeem(100e18, bob, bob, ITranche.TRedemptionParams(
            IStrataCDO.TExitMode.Fee, 0.03e18, 0, hex"01")), 97e18);
        _identity();
        vm.revertToState(snap);
        vm.prank(bob);
        assertEq(srt.withdraw(97e18, bob, bob, ITranche.TRedemptionParams(
            IStrataCDO.TExitMode.Fee, 0.03e18, 0, hex"01")), 100e18);
        _identity();
    }

    function test_erc4626OptionsRedeemPreviewMatchesExecution() public {
        _erc4626Mode();
        _fee(100e18, hex"01", 200);
        assertEq(srt.previewRedeem(address(token), 100e18, hex"01"), 98e18);
        vm.prank(bob);
        assertEq(srt.redeem(100e18, bob, bob, ITranche.TRedemptionParams(
            IStrataCDO.TExitMode.ERC4626, 0.02e18, 0, hex"01")), 98e18);
        _identity();
    }

    function test_erc4626OptionsWithdrawPreviewMatchesExecution() public {
        _erc4626Mode();
        _fee(98e18, hex"02", 200);
        assertEq(srt.previewWithdraw(address(token), 98e18, hex"02"), 100e18);
        vm.prank(bob);
        assertEq(srt.withdraw(98e18, bob, bob, ITranche.TRedemptionParams(
            IStrataCDO.TExitMode.ERC4626, 0.02e18, 0, hex"02")), 100e18);
        _identity();
    }

    function test_singleBasisPointScalesExactly() public {
        _fee(100e18, hex"01", 1);
        assertEq(srt.previewRedeem(address(token), 100e18, hex"01"), 99.99e18);
        vm.prank(bob);
        assertEq(srt.redeem(100e18, bob, bob, ITranche.TRedemptionParams(
            IStrataCDO.TExitMode.Fee, 0.0001e18, 0, hex"01")), 99.99e18);
        _identity();
    }

    function test_lockDefersStrategyFeeUntilFinalizationWithNewOptions() public {
        SharesCooldown cooldown = SharesCooldown(address(new ERC1967Proxy(address(new SharesCooldown()), bytes(""))));
        cooldown.initialize(address(this), address(acm));
        cooldown.setTwoStepConfigManager(address(this));
        acm.grantRole(keccak256("COOLDOWN_WORKER_ROLE"), address(cdo));
        // The shared fixture has no cooldown. Install the same CDO code with this immutable dependency.
        bytes32 implementationSlot = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
        address implementation = address(new StrataCDO(IERC20Metadata(address(token)), ISharesCooldown(address(cooldown))));
        vm.store(address(cdo), implementationSlot, bytes32(uint256(uint160(implementation))));
        ISharesCooldown.TExitParams memory exit = ISharesCooldown.TExitParams(0, 1 days);
        cooldown.setVaultExitBounds(address(srt), ISharesCooldown.TExitUpperBounds(0, 0, exit, exit, exit));
        _fee(100e18, hex"01", 100);
        _fee(100e18, hex"02", 200);
        assertEq(srt.previewRedeem(address(token), 100e18, hex"01"), 100e18);
        vm.prank(bob);
        srt.redeem(100e18, bob, bob, ITranche.TRedemptionParams(IStrataCDO.TExitMode.SharesLock, 0, 1 days, hex"01"));
        assertEq(srt.balanceOf(address(cooldown)), 100e18);
        assertEq(token.balanceOf(bob), 0);
        vm.warp(block.timestamp + 1 days);
        vm.prank(bob);
        cooldown.finalizeWithOverrides(IERC20(address(srt)), address(token), bob, hex"02");
        assertEq(token.balanceOf(bob), 98e18);
        assertEq(srt.balanceOf(address(cooldown)), 0);
        _identity();
    }
}
