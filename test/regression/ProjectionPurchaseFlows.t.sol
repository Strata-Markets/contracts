// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {RoundTripStackBase} from "../PoC/Cyfrin/SeniorRoundTripProjection.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {RiskPremiumStatic} from "../../contracts/tranches/accounting/premium/RiskPremiumStatic.sol";
import {UD60x18} from "@prb/math/src/ud60x18/ValueType.sol";
import {BoughtProjectionTestLib} from "../utils/BoughtProjectionTestLib.sol";

/// @notice FLOW-01: real CDO/Tranche deposits and redemptions with live pricing and multiple holders.
/// @dev Negative projection exists only in MTM; DYS exercises increasing APR projection instead.
abstract contract ProjectionPurchaseFlowsBase is RoundTripStackBase {
    DYSAccounting a;
    address dave = makeAddr("dave");
    address eve = makeAddr("eve");
    function _mtm() internal pure virtual returns (bool);

    function setUp() public {
        vm.warp(1_750_000_000);
        address impl = _mtm()
            ? address(new MTMAccounting(18, false, true, false, true, false, true))
            : address(new DYSAccounting(18, false, false, false, true, false));
        a = DYSAccounting(_deploy(impl, 50_000_000_000, 100_000_000_000, 3650 days));
        a.setRiskModel(new RiskPremiumStatic(UD60x18.wrap(0.5e18)));
        a.setFloorRate(0.01e18);
        _deposit(jrt, alice, 1000e18);
        _deposit(srt, bob, 1000e18);
        vm.warp(block.timestamp + (_mtm() ? 1 hours : 30 days));
        if (_mtm()) { strategy.setTotalAssets(2040e18); }
        _poke();
    }

    function _invariants() internal view {
        BoughtProjectionTestLib.Projection memory b = BoughtProjectionTestLib.read(address(a));
        assertGe(b.net + int256(b.losses), 0, "gross purchased gains stay nonnegative");
        if (!_mtm()) {
            assertGe(a.srtPnLProjected(), 0);
            assertEq(b.losses, 0);
        }
        assertEq(a.jrtBaseNav() + a.srtBaseNav() + a.reserveNav() + a.underwriterFeeNav(),
            a.nav() + a.insuranceAmount());
        assertEq(srt.totalSupply(), srt.balanceOf(bob) + srt.balanceOf(carol)
            + srt.balanceOf(dave) + srt.balanceOf(eve), "all Senior shares belong to tracked users");
    }

    function _enter(address who, uint256 assets) internal returns (uint256 shares) {
        _poke();
        uint256 beforeShares = srt.balanceOf(who);
        uint256 beforeCash = token.balanceOf(who);
        uint256 preview = srt.previewDeposit(assets);
        shares = _deposit(srt, who, assets);
        assertEq(shares, preview, "mint matches preview");
        assertEq(srt.balanceOf(who), beforeShares + shares);
        assertEq(token.balanceOf(who), beforeCash, "new fixture capital fully deposited");
        _invariants();
    }

    function _leave(address who, uint256 shares) internal returns (uint256 assets) {
        _poke();
        BoughtProjectionTestLib.Projection memory b = BoughtProjectionTestLib.read(address(a));
        int256 flowProjection = a.srtPnLProjected() - int256(a.srtPaidProjected()) + b.net;
        uint256 paid = a.srtPaidProjected();
        uint256 senior = a.srtBaseNav();
        uint256 beforeShares = srt.balanceOf(who);
        uint256 cash = token.balanceOf(who);
        uint256 preview = srt.previewRedeem(shares);
        vm.prank(who);
        assets = srt.redeem(shares, who, who);
        assertEq(assets, preview);
        assertEq(token.balanceOf(who), cash + assets, "actual user proceeds");
        assertEq(srt.balanceOf(who), beforeShares - shares);
        if (flowProjection > 0) {
            uint256 gainOut = assets * uint256(flowProjection) / senior;
            uint256 boughtGains = uint256(b.net + int256(b.losses));
            uint256 unmatched = gainOut > boughtGains ? gainOut - boughtGains : 0;
            assertEq(a.srtPaidProjected(), paid + unmatched, "only gain not purchased becomes paid projection");
        } else {
            assertEq(a.srtPaidProjected(), paid, "loss exit cannot create paid gain");
        }
        _invariants();
    }

    function _settle() internal {
        if (_mtm()) { strategy.setEpochDuration(0); }
        vm.warp(block.timestamp + 1);
        uint256 value = a.nav() + 20e18; // Genuine positive epoch PnL, not a synthetic flat reconciliation.
        uint256 held = token.balanceOf(address(strategy));
        if (held < value) { token.mint(address(strategy), value - held); }
        strategy.updateTotalAssets(value);
        _poke();
        assertEq(a.srtPnLProjected(), 0);
        assertEq(a.srtPaidProjected(), 0);
        BoughtProjectionTestLib.Projection memory b = BoughtProjectionTestLib.read(address(a));
        assertEq(b.net, 0);
        assertEq(b.losses, 0);
        _invariants();
    }

    function _tripsAndControl() internal {
        uint256 snapshot = vm.snapshotState();
        _settle();
        uint256 expectedSenior = a.srtBaseNav();
        uint256 expectedJunior = a.jrtBaseNav();
        uint256 expectedBob = srt.previewRedeem(srt.balanceOf(bob));
        assertTrue(vm.revertToState(snapshot));
        uint256 beforePaid = a.srtPaidProjected();
        BoughtProjectionTestLib.Projection memory beforeBought = BoughtProjectionTestLib.read(address(a));
        for (uint256 i; i < 4; ++i) {
            address who = i % 2 == 0 ? carol : eve;
            uint256 amount = (100 + i * 37) * 1e18;
            uint256 shares = _enter(who, amount);
            uint256 out = _leave(who, shares / 3);
            out += _leave(who, shares - shares / 3);
            assertApproxEqAbs(out, amount, 4, "split same-price round trip returns user capital");
        }
        assertApproxEqAbs(a.srtPaidProjected(), beforePaid, 20, "no phantom paid projection from repeated purchases");
        BoughtProjectionTestLib.Projection memory afterBought = BoughtProjectionTestLib.read(address(a));
        assertApproxEqAbs(afterBought.net, beforeBought.net, 20);
        assertApproxEqAbs(afterBought.losses, beforeBought.losses, 20);
        _settle();
        assertApproxEqAbs(a.srtBaseNav(), expectedSenior, 100, "same Senior settlement as no churn");
        assertApproxEqAbs(a.jrtBaseNav(), expectedJunior, 100, "Junior not charged phantom yield");
        assertApproxEqAbs(srt.previewRedeem(srt.balanceOf(bob)), expectedBob, 100, "incumbent economics unchanged");
    }

    function test_multipleUsersRepeatedDepositThenPartialRedeems() public { _tripsAndControl(); }

    function test_redeemThenDepositOffsetsPaidGains() public {
        for (uint256 i; i < 3; ++i) {
            address seller = i == 0 ? bob : carol;
            uint256 out = _leave(seller, srt.balanceOf(seller) / 2);
            assertGt(a.srtPaidProjected(), 0, "incumbent legitimately realizes gain");
            _enter(carol, out);
            assertApproxEqAbs(a.srtPaidProjected(), 0, 20, "replacement deposit funds paid projection");
        }
        _tripsAndControl();
    }

    function test_projectionChangesBetweenPartialExitsAndNewPurchases() public {
        uint256 shares = _enter(dave, 200e18);
        _leave(dave, shares / 3);
        vm.warp(block.timestamp + 1 hours);
        if (_mtm()) { strategy.setTotalAssets(a.nav() - 20e18); }
        _poke();
        _enter(eve, 150e18);
        _leave(bob, srt.balanceOf(bob) / 4);
        vm.warp(block.timestamp + 1 hours);
        if (_mtm()) { strategy.setTotalAssets(a.nav() + 60e18); }
        _poke();
        _leave(eve, srt.balanceOf(eve) / 2);
        _leave(dave, srt.balanceOf(dave));
        _settle();
    }

    function test_reconciliationBetweenBothOperationOrders() public {
        uint256 shares = _enter(dave, 200e18);
        _settle();
        _leave(dave, shares / 2);
        assertEq(a.srtPaidProjected(), 0, "settled gain is not paid projection");
        uint256 out = _leave(bob, srt.balanceOf(bob) / 4);
        _settle();
        _enter(eve, out);
        assertEq(a.srtPaidProjected(), 0);
        assertEq(BoughtProjectionTestLib.read(address(a)).net, 0, "new epoch does not match stale purchase credit");
    }
}

contract DYSProjectionPurchaseFlowsTest is ProjectionPurchaseFlowsBase {
    function _mtm() internal pure override returns (bool) { return false; }
}
contract MTMProjectionPurchaseFlowsTest is ProjectionPurchaseFlowsBase {
    function _mtm() internal pure override returns (bool) { return true; }
    function test_lossPurchaseThenGainRoundTrips() public {
        strategy.setTotalAssets(a.nav() - 20e18);
        _poke();
        _enter(dave, a.srtBaseNav());
        assertGt(BoughtProjectionTestLib.read(address(a)).losses, 0);
        strategy.setTotalAssets(a.nav() + 40e18);
        _poke();
        assertGt(a.srtPnLProjected(), 0);
        _tripsAndControl();
    }
    function test_gainPurchaseThenLossRoundTrips() public {
        _enter(dave, a.srtBaseNav());
        assertGt(BoughtProjectionTestLib.read(address(a)).net, 0);
        strategy.setTotalAssets(a.nav() - 20e18);
        _poke();
        assertLt(a.srtPnLProjected(), 0);
        _tripsAndControl();
    }
    function test_lossRedeemThenDepositDoesNotInventPaidGain() public {
        strategy.setTotalAssets(a.nav() - 20e18);
        _poke();
        uint256 out = _leave(bob, srt.balanceOf(bob) / 2);
        _enter(dave, out);
        assertEq(a.srtPaidProjected(), 0);
        // A loss exit realizes the exiter's loss; recovery allocation need not equal deposit-first churn.
        strategy.setTotalAssets(a.nav());
        _poke();
        _tripsAndControl();
    }
}
