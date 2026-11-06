// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {SaturnRoutePauseStackBase} from "../PoC/Cyfrin/TrancheMaxViewsSaturnRoutePauses.t.sol";
import {Tranche} from "../../contracts/tranches/Tranche.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice FLOW-03 production SaturnStrategy routing with a controllable external vault.
contract FullStackTokenSettlementTest is SaturnRoutePauseStackBase {
    function setUp() public {
        vm.warp(1_750_000_000);
        _deploySaturnStack();
        _deposit(jrt, alice, 1000e6);
        _deposit(srt, bob, 1000e6);
        // Non-unit exchange rate and different token decimals (USDat 6, sUSDat 18).
        token.mint(address(sUSDat), 740e6);
        sUSDat.setUsdatBalance(2740e6);
        vm.prank(carol);
        jrt.burnSharesAsFee(0, carol);
    }

    function _identity() internal view {
        assertEq(accounting.jrtBaseNav() + accounting.srtBaseNav() + accounting.reserveNav()
            + accounting.underwriterFeeNav(), accounting.nav() + accounting.insuranceAmount());
    }

    function _tokensForUser() internal {
        token.mint(carol, 500e6);
        vm.startPrank(carol);
        token.approve(address(sUSDat), 500e6);
        sUSDat.deposit(500e6, carol);
        sUSDat.approve(address(jrt), type(uint256).max);
        sUSDat.approve(address(srt), type(uint256).max);
        vm.stopPrank();
    }

    function _operations(Tranche t) internal {
        address route = address(sUSDat);
        uint256 amount = 20e18 + 123;
        uint256 quote = t.previewDeposit(route, amount);
        uint256 beforeTokens = sUSDat.balanceOf(carol);
        vm.prank(carol);
        assertEq(t.deposit(route, amount, carol), quote);
        assertEq(beforeTokens - sUSDat.balanceOf(carol), amount);
        _identity();

        uint256 shares = 10e18;
        quote = t.previewMint(route, shares);
        beforeTokens = sUSDat.balanceOf(carol);
        uint256 beforeShares = t.balanceOf(carol);
        vm.prank(carol);
        assertEq(t.mint(route, shares, carol), quote);
        assertEq(beforeTokens - sUSDat.balanceOf(carol), quote);
        assertEq(t.balanceOf(carol) - beforeShares, shares);
        _identity();

        amount = 3e18 + 123;
        // The token request is quantized to six-decimal base assets, then Saturn
        // re-quotes staked tokens with ceil rounding. Test the actual payout separately.
        uint256 baseOut = saturn.convertToAssets(route, amount, Math.Rounding.Floor);
        uint256 tokensOut = saturn.convertToTokens(route, baseOut, Math.Rounding.Ceil);
        assertLe(amount - tokensOut, saturn.convertToTokens(route, 1, Math.Rounding.Ceil));
        quote = t.previewWithdraw(route, amount);
        beforeTokens = sUSDat.balanceOf(carol);
        beforeShares = t.balanceOf(carol);
        assertGe(t.maxWithdraw(route, carol), amount);
        vm.prank(carol);
        assertEq(t.withdraw(route, amount, carol, carol), quote);
        assertEq(sUSDat.balanceOf(carol) - beforeTokens, tokensOut);
        assertEq(beforeShares - t.balanceOf(carol), quote);
        _identity();

        shares = t.balanceOf(carol) / 2;
        quote = t.previewRedeem(route, shares);
        beforeTokens = sUSDat.balanceOf(carol);
        vm.prank(carol);
        assertEq(t.redeem(route, shares, carol, carol), quote);
        assertEq(sUSDat.balanceOf(carol) - beforeTokens, quote);
        _identity();
    }

    function test_stakedRouteAllFourOperationsBothTranches() public {
        _tokensForUser();
        _operations(jrt);
        _operations(srt);
    }

    function test_conversionRoundingAtNonUnitExchangeRate() public view {
        uint256 assets = 17e6 + 1;
        uint256 down = saturn.convertToTokens(address(sUSDat), assets, Math.Rounding.Floor);
        uint256 up = saturn.convertToTokens(address(sUSDat), assets, Math.Rounding.Ceil);
        assertLe(up - down, 1);
        assertLe(saturn.convertToAssets(address(sUSDat), down, Math.Rounding.Floor), assets);
        assertGe(saturn.convertToAssets(address(sUSDat), up, Math.Rounding.Ceil), assets);
    }

    function test_convertedExitFeesMatchPreviewAndRetainNav() public {
        _tokensForUser();
        cdo.setTwoStepConfigManager(address(this));
        cdo.setExitFees(0.01e18, 0.01e18);
        accounting.setFeeRetentionBps(0.5e18, 0.5e18);
        uint256 reserveBefore = accounting.reserveNav();
        uint256 shares = 100e18;
        uint256 quote = srt.previewRedeem(address(sUSDat), shares);
        uint256 beforeTokens = sUSDat.balanceOf(bob);
        vm.prank(bob);
        srt.redeem(address(sUSDat), shares, bob, bob);
        assertEq(sUSDat.balanceOf(bob) - beforeTokens, quote);
        assertGt(accounting.reserveNav(), reserveBefore);
        _identity();
    }

    function test_baseRouteDepositAndMintChargeUnderlyingDepositFee() public {
        address recipient = makeAddr("underlyingFeeRecipient");
        sUSDat.setFeeRecipient(recipient);
        sUSDat.setDepositFeeBps(10); // 0.1%, queried by the production strategy.
        uint256 amount = 100e6 + 1;
        uint256 quote = jrt.previewDeposit(amount);
        uint256 fee = Math.mulDiv(amount, 10, 10_000, Math.Rounding.Ceil);
        assertEq(_deposit(jrt, carol, amount), quote);
        assertEq(token.balanceOf(recipient), fee);
        _identity();

        uint256 shares = 10e18;
        amount = srt.previewMint(shares);
        token.mint(carol, amount);
        uint256 beforeShares = srt.balanceOf(carol);
        vm.startPrank(carol);
        token.approve(address(srt), amount);
        assertEq(srt.mint(shares, carol), amount);
        vm.stopPrank();
        assertEq(srt.balanceOf(carol) - beforeShares, shares);
        assertEq(token.balanceOf(recipient), fee + Math.mulDiv(amount, 10, 10_000, Math.Rounding.Ceil));
        _identity();
    }
}
