// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {RoundTripStackBase} from "../PoC/Cyfrin/SeniorRoundTripProjection.t.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Tranche} from "../../contracts/tranches/Tranche.sol";
import {IStrataCDO} from "../../contracts/tranches/interfaces/IStrataCDO.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {RiskPremiumStatic} from "../../contracts/tranches/accounting/premium/RiskPremiumStatic.sol";
import {UD60x18} from "@prb/math/src/ud60x18/ValueType.sol";

/// @notice FLOW-02: SIP-10 recovery attribution, not universal round-trip neutrality.
/// @dev Real CDO/Tranches, no fees or benchmark; loss is temporary MTM PnL at par.
abstract contract RecoveryAllocationPolicyBase is RoundTripStackBase {
    MTMAccounting a;
    uint256 constant MINIMUM_SUPPLY = 0.1e18; // Tranche's terminal-share policy.
    function _conservative() internal pure virtual returns (bool);

    function _liveTranche(string memory name) internal override returns (Tranche) {
        return Tranche(address(new ERC1967Proxy(address(new Tranche(_conservative())),
            abi.encodeWithSelector(Tranche.initialize.selector, address(this), address(acm),
                name, name, IERC20(address(token)), IStrataCDO(address(cdo))))));
    }

    function setUp() public {
        vm.warp(1_750_000_000);
        a = MTMAccounting(_deploy(
            address(new MTMAccounting(18, false, true, false, true, _conservative(), true)),
            0, 0, 7 days));
        a.setRiskModel(new RiskPremiumStatic(UD60x18.wrap(0.5e18)));
        _deposit(jrt, alice, 1000e18);
        _deposit(srt, bob, 1000e18);
        a.setFloorRate(0.01e18);
        vm.warp(block.timestamp + 1 hours);
        strategy.setTotalAssets(1980e18);
        _poke();
        assertEq(a.srtPnLProjected(), -5e18);
        assertEq(srt.totalAssetsRedeemable(), 995e18);
        assertEq(jrt.totalAssetsRedeemable(), 985e18);
    }

    function _redeem(Tranche t, address user, uint256 shares) internal returns (uint256 out) {
        uint256 cash = token.balanceOf(user);
        vm.prank(user);
        out = t.redeem(shares, user, user);
        assertEq(token.balanceOf(user), cash + out);
    }

    function _recover(uint256 senior, uint256 junior) internal {
        uint256 anchor = a.lastReconciliation();
        // Full economic recovery, adjusted for actual deposits/withdrawals. This is NOT a new settlement.
        strategy.setTotalAssets(a.nav());
        _poke();
        assertEq(a.lastReconciliation(), anchor, "flat settled NAV does not close epoch");
        assertEq(a.srtPnLProjected(), 0);
        assertApproxEqAbs(a.srtBaseNav(), senior, 100);
        assertApproxEqAbs(a.jrtBaseNav(), junior, 100);
        assertEq(a.jrtBaseNav() + a.srtBaseNav() + a.reserveNav() + a.underwriterFeeNav(), a.nav());
    }

    function test_seniorExitFinalizesLossInJuniorsFavor() public {
        uint256 out = _redeem(srt, bob, 500e18);
        assertApproxEqAbs(out, 497.5e18, 2);
        assertApproxEqAbs(a.srtPnLProjected(), -2.5e18, 2);
        _recover(500e18, 1002.5e18);
        assertApproxEqAbs(srt.previewRedeem(srt.balanceOf(bob)), 500e18, 3);
        assertApproxEqAbs(token.balanceOf(bob) + srt.previewRedeem(srt.balanceOf(bob)), 997.5e18, 4);
        assertApproxEqAbs(jrt.previewRedeem(1e18), 1.0025e18, 2);
    }

    function test_newDepositDoesNotUndoEarlierSeniorLossFinalization() public {
        uint256 out = _redeem(srt, bob, 500e18);
        _deposit(srt, carol, out);
        _recover(997.5e18, 1002.5e18);
        if (_conservative()) {
            assertApproxEqAbs(srt.balanceOf(carol), 497.5e18, 3, "entry at settled PPS");
            assertApproxEqAbs(srt.previewRedeem(srt.balanceOf(bob)), 500e18, 4);
        } else {
            assertGt(srt.balanceOf(carol), out, "entry buys discounted shares");
            assertLt(srt.previewRedeem(srt.balanceOf(bob)), 500e18, "remaining recovery shared with entrant");
            assertGt(srt.previewRedeem(srt.balanceOf(carol)), out);
        }
    }

    function test_depositDuringDipSharesRecoveryOnlyWithLivePricing() public {
        uint256 shares = _deposit(srt, carol, 995e18);
        _recover(1995e18, 1000e18);
        if (_conservative()) {
            assertEq(shares, 995e18);
            assertApproxEqAbs(srt.previewRedeem(srt.balanceOf(bob)), 1000e18, 3);
            assertApproxEqAbs(srt.previewRedeem(shares), 995e18, 3);
        } else {
            assertApproxEqAbs(shares, 1000e18, 3);
            assertApproxEqAbs(srt.previewRedeem(srt.balanceOf(bob)), 997.5e18, 3);
            assertApproxEqAbs(srt.previewRedeem(shares), 997.5e18, 3);
        }
    }

    function test_juniorExitRecoveryRemainsWithJunior() public {
        uint256 out = _redeem(jrt, alice, 500e18);
        assertApproxEqAbs(out, 492.5e18, 2);
        _recover(1000e18, 507.5e18);
        assertApproxEqAbs(jrt.previewRedeem(jrt.balanceOf(alice)), 507.5e18, 3);
        assertApproxEqAbs(jrt.previewRedeem(1e18), 1.015e18, 2);
        assertApproxEqAbs(srt.previewRedeem(srt.balanceOf(bob)), 1000e18, 3);
    }

    function test_lastHolderCannotEmptyTrancheOrLeaveSubminimumDust() public {
        for (uint256 i; i < 2; ++i) {
            Tranche t = i == 0 ? srt : jrt;
            address user = i == 0 ? bob : alice;
            uint256 supply = t.totalSupply();
            uint256 nav = a.nav();
            uint256 maximum = t.maxRedeem(user);
            uint256[2] memory requests = [supply, supply - MINIMUM_SUPPLY + 1];
            for (uint256 k; k < requests.length; ++k) {
                if (requests[k] > maximum) {
                    vm.expectRevert(abi.encodeWithSelector(
                        bytes4(keccak256("ERC4626ExceededMaxRedeem(address,uint256,uint256)")),
                        user, requests[k], maximum));
                } else {
                    vm.expectRevert(bytes4(keccak256("MinSharesViolation()")));
                }
                vm.prank(user);
                t.redeem(requests[k], user, user);
            }
            assertEq(t.totalSupply(), supply, "rejected terminal exit is atomic");
            assertEq(a.nav(), nav);
        }
    }

    function test_fullUserExitResidualSharesAndReopening() public {
        // A user may exit fully if another holder retains the protocol's minimum supply.
        vm.prank(bob);
        srt.transfer(carol, MINIMUM_SUPPLY);
        uint256 out = _redeem(srt, bob, srt.balanceOf(bob));
        assertApproxEqAbs(out, 994.9005e18, 3);
        assertEq(srt.balanceOf(bob), 0);
        assertEq(srt.totalSupply(), MINIMUM_SUPPLY);
        cdo.setActionStates(address(srt), false, true);
        assertEq(srt.maxDeposit(bob), 0);
        _recover(0.1e18, 1004.9995e18);
        cdo.setActionStates(address(srt), true, true);
        uint256 newShares = _deposit(srt, bob, 100e18);
        assertGt(newShares, 0);
        assertApproxEqAbs(srt.previewRedeem(newShares), 100e18, 1000, "new capital does not inherit finalized loss");
        assertApproxEqAbs(srt.previewRedeem(srt.balanceOf(carol)), 0.1e18, 1000);
        assertApproxEqAbs(a.jrtBaseNav(), 1004.9995e18, 100, "reopening does not reverse Junior recovery");
    }
}

contract LiveRecoveryAllocationPolicyTest is RecoveryAllocationPolicyBase {
    function _conservative() internal pure override returns (bool) { return false; }
}
contract ConservativeRecoveryAllocationPolicyTest is RecoveryAllocationPolicyBase {
    function _conservative() internal pure override returns (bool) { return true; }
}
