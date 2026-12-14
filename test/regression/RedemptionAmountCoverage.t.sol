// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import { UnlockedCoverageBase } from "../PoC/Cyfrin/UnlockedCoverage.t.sol";
import { IStrataCDO } from "../../contracts/tranches/interfaces/IStrataCDO.sol";
import { ITranche } from "../../contracts/tranches/interfaces/ITranche.sol";
import { ISharesCooldown } from "../../contracts/tranches/interfaces/cooldown/ISharesCooldown.sol";

contract RedemptionAmountCoverageTest is UnlockedCoverageBase {
    function setUp() public {
        _deployMTMStack(AccFlags({benchmark: false, mtmProjection: true}));
        acm.grantRole(keccak256("COOLDOWN_WORKER_ROLE"), address(cdo));
        cooldown.setTwoStepConfigManager(address(this));
        _deposit(jrt, alice, 250 ether);
        _deposit(srt, bob, 1_000 ether);
        _setBounds(address(jrt));
        _setBounds(address(srt));
    }

    function _setBounds(address vault) internal {
        // Match the intended policy, including its non-monotonic lock durations.
        cooldown.setVaultExitBounds(vault, ISharesCooldown.TExitUpperBounds({
            p0: 50_000,
            p1: 200_000,
            r0: ISharesCooldown.TExitParams(0, 7 days),
            r1: ISharesCooldown.TExitParams(0, 14 days),
            r2: ISharesCooldown.TExitParams(0, 0)
        }));
    }

    function _assertMode(address vault, address owner, uint256 amount, uint32 lockTime) internal view {
        (IStrataCDO.TExitMode mode, uint256 fee, uint32 duration) = cdo.calculateExitMode(vault, owner, amount);
        assertEq(uint256(mode), uint256(lockTime == 0 ? IStrataCDO.TExitMode.Fee : IStrataCDO.TExitMode.SharesLock));
        assertEq(fee, 0);
        assertEq(duration, lockTime);
    }

    function _checkJuniorExit(bool redeemShares, uint256 amount, uint32 lockTime) internal {
        uint256 snapshot = vm.snapshotState();
        assertEq(cdo.coverage(), 250_000);
        _assertMode(address(jrt), alice, amount, lockTime);
        uint256 balanceBefore = token.balanceOf(alice);
        vm.prank(alice);
        if (redeemShares) {
            jrt.redeem(amount, alice, alice);
        } else {
            jrt.withdraw(amount, alice, alice);
        }
        assertEq(jrt.balanceOf(alice), 250 ether - amount);
        if (lockTime == 0) {
            assertEq(token.balanceOf(alice) - balanceBefore, amount);
            assertEq(jrt.balanceOf(address(cooldown)), 0);
        } else {
            assertEq(token.balanceOf(alice), balanceBefore, "request must not pay assets immediately");
            assertEq(jrt.balanceOf(address(cooldown)), amount);
            (uint64 unlockAt, uint192 lockedShares, address outputToken,) = cooldown.activeRequests(address(jrt), alice, 0);
            assertEq(unlockAt, block.timestamp + lockTime);
            assertEq(lockedShares, amount);
            assertEq(outputToken, address(token));
        }
        assertEq(cdo.coverage(), (250 ether - amount) * 1_000_000 / 1_000 ether);
        assertTrue(vm.revertToState(snapshot));
    }

    function test_redeemAmountSelectsAllThreeBands() public {
        _checkJuniorExit(true, 10 ether, 0);       // 24%: immediate
        _checkJuniorExit(true, 150 ether, 14 days); // 10%: middle band
        _checkJuniorExit(true, 200 ether, 7 days);  // 5%: lower band and accounting withdrawal limit
    }

    function test_withdrawAmountSelectsAllThreeBands() public {
        _checkJuniorExit(false, 10 ether, 0);
        _checkJuniorExit(false, 150 ether, 14 days);
        _checkJuniorExit(false, 200 ether, 7 days);
    }

    function test_exactThresholdsUseInclusiveUpperBounds() public {
        _checkJuniorExit(true, 49 ether, 0);       // 20.1%
        _checkJuniorExit(true, 50 ether, 14 days); // exactly 20%
        _checkJuniorExit(true, 199 ether, 14 days); // 5.1%
        _checkJuniorExit(true, 200 ether, 7 days); // exactly 5%
    }

    function test_seniorRedemptionCanRemoveLock() public {
        // Existing locked Junior shares leave 10% unlocked coverage.
        vm.prank(alice);
        jrt.transfer(address(cooldown), 150 ether);
        assertEq(cdo.coverage(), 100_000);
        uint256 snapshot = vm.snapshotState();
        _assertMode(address(srt), bob, 100 ether, 14 days);
        vm.prank(bob);
        srt.redeem(100 ether, bob, bob);
        (uint64 unlockAt, uint192 shares,,) = cooldown.activeRequests(address(srt), bob, 0);
        assertEq(unlockAt, block.timestamp + 14 days);
        assertEq(shares, 100 ether);
        assertEq(token.balanceOf(bob), 0);

        assertTrue(vm.revertToState(snapshot));
        _assertMode(address(srt), bob, 600 ether, 0); // 100 / 400 = 25%
        vm.prank(bob);
        srt.redeem(600 ether, bob, bob);
        assertEq(token.balanceOf(bob), 600 ether);
        assertEq(srt.balanceOf(address(cooldown)), 0);
        assertEq(cdo.coverage(), 250_000);
    }

    function test_seniorAmountAtOrAboveUnlockedNavDoesNotDivideByZero() public view {
        _assertMode(address(srt), bob, 1_000 ether, 0);
        _assertMode(address(srt), bob, 1_001 ether, 0);
    }

    function test_cooldownOwnerBypassesAmountAwareBands() public view {
        (IStrataCDO.TExitMode mode, uint256 fee, uint32 duration) =
            cdo.calculateExitMode(address(jrt), address(cooldown), 250 ether);
        assertEq(uint256(mode), uint256(IStrataCDO.TExitMode.ERC4626));
        assertEq(fee, 0);
        assertEq(duration, 0);
    }

    function test_seniorLockAndCancelCannotBypassJuniorFloor() public {
        vm.prank(alice);
        jrt.redeem(150 ether, alice, alice);

        // Make Senior locks reachable even at the high request-adjusted coverage.
        cooldown.setVaultExitBounds(address(srt), ISharesCooldown.TExitUpperBounds({
            p0: 50_000, p1: 200_000,
            r0: ISharesCooldown.TExitParams(0, 7 days),
            r1: ISharesCooldown.TExitParams(0, 7 days),
            r2: ISharesCooldown.TExitParams(0, 7 days)
        }));
        vm.prank(bob);
        srt.redeem(850 ether, bob, bob);
        assertEq(srt.balanceOf(address(cooldown)), 850 ether);
        assertEq(cdo.coverage(), 100_000, "Senior locks must not raise coverage");
        assertEq(jrt.maxWithdraw(alice), 50 ether);

        vm.expectRevert(ITranche.UnlockedCoverageLimitExceeded.selector);
        vm.prank(alice);
        jrt.withdraw(60 ether, alice, alice);
        vm.expectRevert(ITranche.UnlockedCoverageLimitExceeded.selector);
        vm.prank(alice);
        jrt.redeem(60 ether, alice, alice);

        vm.prank(bob);
        cooldown.cancel(srt, bob, 0, ISharesCooldown.TCancelGuard({shares: 850 ether}));
        assertEq(srt.balanceOf(bob), 1_000 ether);
        assertEq(cdo.coverage(), 100_000, "Cancellation must not change coverage");
    }

    function test_pendingLocksBlockNewWithdrawAndRedeemBelowFloor() public {
        vm.prank(alice);
        jrt.redeem(150 ether, alice, alice);
        assertEq(cdo.coverage(), 100_000);

        // Total NAV still allows this exit, but only 50 unlocked Junior remains withdrawable.
        assertGt(cdo.maxWithdraw(address(jrt), alice), 51 ether);
        assertEq(jrt.maxWithdraw(alice), 50 ether);
        assertEq(jrt.maxWithdraw(address(token), alice), 50 ether);
        assertEq(jrt.maxRedeem(alice), 50 ether);
        (IStrataCDO.TExitMode mode,,) = cdo.calculateExitMode(address(jrt), alice, 51 ether);
        assertEq(uint256(mode), uint256(IStrataCDO.TExitMode.CoverageBlocked));

        vm.expectRevert(ITranche.UnlockedCoverageLimitExceeded.selector);
        vm.prank(alice);
        jrt.withdraw(51 ether, alice, alice);
        vm.expectRevert(ITranche.UnlockedCoverageLimitExceeded.selector);
        vm.prank(alice);
        jrt.redeem(51 ether, alice, alice);
        assertEq(jrt.balanceOf(address(cooldown)), 150 ether);

        // Exactly the remaining headroom is permitted for either entry point.
        uint256 snapshot = vm.snapshotState();
        uint256 maxAssets = jrt.maxWithdraw(alice);
        vm.prank(alice);
        jrt.withdraw(maxAssets, alice, alice);
        assertEq(cdo.coverage(), 50_000);
        assertTrue(vm.revertToState(snapshot));
        uint256 maxShares = jrt.maxRedeem(alice);
        vm.prank(alice);
        jrt.redeem(maxShares, alice, alice);
        assertEq(cdo.coverage(), 50_000);
    }

    function test_floorUsesRoundedCoverageAndCurrentSetting() public {
        vm.prank(alice);
        jrt.transfer(address(cooldown), 150 ether);
        accounting.setMinimumJrtSrtRatio(0.0400001e18);
        uint256 limit = 100 ether - 1_000 ether * 0.0400001e18 / 1e18;
        // Exact sub-ppm floor rounds down to 40_000 ppm, so the request is conservatively blocked.
        (IStrataCDO.TExitMode mode,,) = cdo.calculateExitMode(address(jrt), alice, limit);
        assertEq(uint256(mode), uint256(IStrataCDO.TExitMode.CoverageBlocked));
        // At the next whole ppm, the rounded coverage satisfies the floor.
        _assertMode(address(jrt), alice, 100 ether - 1_000 ether * 40_001 / 1_000_000, 7 days);
        // Public maxima assume configured ratios have at most three decimal places.
        accounting.setMinimumJrtSrtRatio(0.041e18);
        assertEq(jrt.maxWithdraw(alice), 59 ether);
        assertEq(jrt.maxWithdraw(address(token), alice), 59 ether);
        assertEq(jrt.maxRedeem(alice), 59 ether);
        _assertMode(address(jrt), alice, 59 ether, 7 days);
        accounting.setMinimumJrtSrtRatio(0.04e18);
        _assertMode(address(jrt), alice, 60 ether, 7 days);
    }

    function test_publicMaximaPreserveSeniorAndCooldownBypassBelowFloor() public {
        vm.prank(alice);
        jrt.transfer(address(cooldown), 220 ether);
        assertEq(jrt.maxWithdraw(alice), 0);
        assertEq(jrt.maxWithdraw(address(token), alice), 0);
        assertEq(jrt.maxRedeem(alice), 0);
        assertEq(jrt.maxRedeem(address(cooldown)), 220 ether);
        assertEq(jrt.maxWithdraw(address(cooldown)), 220 ether);
        assertEq(srt.maxRedeem(bob), 1_000 ether);
        assertEq(srt.maxWithdraw(bob), 1_000 ether);
    }

    function test_publicMaximaConservativelyApplyUnlockedFloorWithoutLockBand() public {
        vm.prank(alice);
        jrt.transfer(address(cooldown), 150 ether);
        cooldown.setVaultExitBounds(address(jrt), ISharesCooldown.TExitUpperBounds({
            p0: 50_000, p1: 200_000,
            r0: ISharesCooldown.TExitParams(0, 0),
            r1: ISharesCooldown.TExitParams(0, 0),
            r2: ISharesCooldown.TExitParams(0, 0)
        }));
        assertEq(jrt.maxRedeem(alice), 50 ether);
        assertEq(jrt.maxWithdraw(alice), 50 ether);
        assertEq(jrt.maxWithdraw(address(token), alice), 50 ether);
    }

    function test_unlockedMaximumPreservesPauseAndAccountingLimit() public {
        assertEq(cdo.maxWithdrawUnlocked(address(jrt), alice), 200 ether);
        cdo.setActionStates(address(jrt), true, false);
        assertEq(cdo.maxWithdrawUnlocked(address(jrt), alice), 0);
        cdo.setActionStates(address(jrt), true, true);
        // Accounting owns grace-period and prospective-NAV restrictions; preserve its result.
        bytes memory query = abi.encodeWithSignature("maxWithdraw(bool,bool)", true, false);
        vm.mockCall(address(accounting), query, abi.encode(uint256(0)));
        assertEq(cdo.maxWithdrawUnlocked(address(jrt), alice), 0);
        vm.mockCall(address(accounting), query, abi.encode(uint256(40 ether)));
        assertEq(cdo.maxWithdrawUnlocked(address(jrt), alice), 40 ether);
        vm.clearMockedCalls();
        assertEq(cdo.maxWithdrawUnlocked(address(jrt), alice), 200 ether);
    }

    function test_publicMaximumUsesLowerJuniorAndHigherSeniorNav() public {
        vm.prank(alice);
        jrt.transfer(address(cooldown), 100 ether);
        bytes memory query = abi.encodeWithSignature("totalAssetsLiveAndSettled()");
        // 150 Junior minus 60 locked, less 5% of 1,200 Senior, leaves 30.
        vm.mockCall(address(accounting), query, abi.encode(250 ether, 1_000 ether, 150 ether, 1_200 ether));
        assertEq(cdo.maxWithdrawUnlocked(address(jrt), alice), 30 ether);
        // The conservative choice must not depend on which side is live or settled.
        vm.mockCall(address(accounting), query, abi.encode(150 ether, 1_200 ether, 250 ether, 1_000 ether));
        assertEq(cdo.maxWithdrawUnlocked(address(jrt), alice), 30 ether);
        vm.clearMockedCalls();
    }

    function test_noPendingLocksUsesReconciledGainBeforeCheckpoint() public {
        vm.warp(block.timestamp + 2 days);
        mtmStrategy.updateTotalAssets(1_375 ether);
        assertEq(accounting.jrtBaseNav(), 250 ether);
        assertEq(jrt.balanceOf(address(cooldown)), 0);
        uint256 liveMax = cdo.maxWithdraw(address(jrt), alice);
        assertGt(liveMax, 200 ether, "pending reconciliation increases withdrawal headroom");
        assertEq(cdo.maxWithdrawUnlocked(address(jrt), alice), liveMax);
        assertEq(jrt.maxWithdraw(alice), liveMax);
        assertEq(jrt.maxWithdraw(address(token), alice), liveMax);
        uint256 sharesMax = jrt.maxRedeem(alice);
        // Both conversions round down; with PPS above one, the round trip can lose two wei.
        assertLe(jrt.quoteRedeem(sharesMax, 0), liveMax);
        assertApproxEqAbs(jrt.quoteRedeem(sharesMax, 0), liveMax, 2);
        // Execution checkpoints the same gain before admitting the quoted request.
        vm.prank(alice);
        jrt.redeem(sharesMax, alice, alice);
        assertGe(cdo.coverage(), 50_000);
    }

    function test_noPendingLocksPreservesReconciledLossLimit() public {
        vm.warp(block.timestamp + 2 days);
        mtmStrategy.updateTotalAssets(1_150 ether);
        assertEq(accounting.jrtBaseNav(), 250 ether);
        uint256 liveMax = cdo.maxWithdraw(address(jrt), alice);
        assertLt(liveMax, 200 ether);
        assertEq(cdo.maxWithdrawUnlocked(address(jrt), alice), liveMax);
        assertEq(jrt.maxWithdraw(alice), liveMax);
        assertEq(jrt.maxWithdraw(address(token), alice), liveMax);
        uint256 sharesMax = jrt.maxRedeem(alice);
        assertApproxEqAbs(jrt.quoteRedeem(sharesMax, 0), liveMax, 1);
        vm.prank(alice);
        jrt.redeem(sharesMax, alice, alice);
        assertGe(cdo.coverage(), 50_000);
    }

    function _checkPendingLocksBeforeReconciliation(uint256 strategyNav) internal {
        vm.prank(alice);
        jrt.redeem(100 ether, alice, alice);
        vm.warp(block.timestamp + 2 days);
        mtmStrategy.updateTotalAssets(strategyNav);
        assertEq(accounting.jrtBaseNav(), 250 ether);
        (uint256 junior, uint256 senior, uint256 juniorSettled, uint256 seniorSettled) = accounting.totalAssetsLiveAndSettled();
        junior = junior < juniorSettled ? junior : juniorSettled;
        senior = senior > seniorSettled ? senior : seniorSettled;
        uint256 expected = junior - junior * 100 ether / 250 ether - (senior * 0.05e18 + 1e18 - 1) / 1e18;
        assertEq(cdo.maxWithdrawUnlocked(address(jrt), alice), expected);
        assertEq(jrt.maxWithdraw(alice), expected);
        assertEq(jrt.maxWithdraw(address(token), alice), expected);
        uint256 maxShares = jrt.maxRedeem(alice);
        assertLe(jrt.quoteRedeem(maxShares, 0), expected);
        assertApproxEqAbs(jrt.quoteRedeem(maxShares, 0), expected, 2);
        // The public quote must match its value after the same pending reconciliation is stored.
        uint256 snapshot = vm.snapshotState();
        vm.prank(address(jrt));
        cdo.updateAccounting();
        assertEq(jrt.maxWithdraw(alice), expected);
        assertEq(jrt.maxRedeem(alice), maxShares);
        assertTrue(vm.revertToState(snapshot));
        vm.prank(alice);
        jrt.withdraw(expected, alice, alice);
        assertGe(cdo.coverage(), 50_000);
        assertTrue(vm.revertToState(snapshot));
        vm.prank(alice);
        jrt.redeem(maxShares, alice, alice);
        assertGe(cdo.coverage(), 50_000);
    }

    function test_pendingLocksQuoteReconciledGainBeforeCheckpoint() public {
        _checkPendingLocksBeforeReconciliation(1_375 ether);
    }

    function test_pendingLocksQuoteReconciledLossBeforeCheckpoint() public {
        _checkPendingLocksBeforeReconciliation(1_150 ether);
    }

    function test_maxRedeemConvertsLockHeadroomAtNonUnitSharePrice() public {
        vm.prank(alice);
        jrt.transfer(address(cooldown), 150 ether);
        vm.warp(block.timestamp + 2 days);
        // Settle the gain so conservative redemption pricing also uses the new share price.
        mtmStrategy.updateTotalAssets(1_375 ether);
        vm.prank(address(jrt));
        cdo.updateAccounting();
        assertGt(jrt.quoteRedeem(1 ether, 0), 1 ether);
        uint256 sharesMax = jrt.maxRedeem(alice);
        assertLt(sharesMax, jrt.balanceOf(alice));
        assertLe(jrt.quoteRedeem(sharesMax, 0), jrt.maxWithdraw(alice));
        vm.prank(alice);
        jrt.redeem(sharesMax, alice, alice);
        assertGe(cdo.coverage(), 50_000);
    }

    function test_tokenMaximumKeepsRouteLimitAndOutputUnits() public {
        vm.prank(alice);
        jrt.transfer(address(cooldown), 150 ether);
        // A route worth two output tokens per base asset must convert the capped amount.
        vm.mockCall(address(mtmStrategy), abi.encodeWithSignature(
            "convertToTokens(address,uint256,uint8)", address(token), 50 ether, uint8(0)
        ), abi.encode(100 ether));
        assertEq(jrt.maxWithdraw(address(token), alice), 100 ether);
        vm.mockCall(address(mtmStrategy), abi.encodeWithSignature(
            "maxWithdraw(address,address,uint256)", address(jrt), address(token), 0
        ), abi.encode(25 ether));
        assertEq(jrt.maxWithdraw(address(token), alice), 25 ether);
        assertEq(jrt.maxWithdraw(alice), 50 ether);
    }

    function test_belowFloorStillAllowsZeroAmountQueriesAndSeniorLocks() public {
        vm.prank(alice);
        jrt.transfer(address(cooldown), 220 ether);
        _assertMode(address(jrt), alice, 0, 7 days);
        _assertMode(address(srt), bob, 10 ether, 7 days);
        vm.prank(bob);
        srt.redeem(10 ether, bob, bob);
        assertEq(srt.balanceOf(address(cooldown)), 10 ether);
    }

    function test_maturedRequestFinalizesAfterCoverageFallsBelowFloor() public {
        vm.prank(alice);
        jrt.redeem(200 ether, alice, alice);
        (uint64 unlockAt,,,) = cooldown.activeRequests(address(jrt), alice, 0);
        vm.warp(unlockAt);
        mtmStrategy.setTotalAssets(1_230 ether);
        vm.prank(address(jrt));
        cdo.updateAccounting();
        assertLt(cdo.coverage(), 50_000);
        assertGt(jrt.quoteRedeem(200 ether, 0), cdo.maxWithdraw(address(jrt), alice));

        vm.prank(alice);
        uint256 finalized = cooldown.finalize(ITranche(address(jrt)), address(token), alice);
        assertEq(finalized, 200 ether);
        assertEq(jrt.balanceOf(address(cooldown)), 0);
        assertGt(token.balanceOf(alice), 0);
    }

    function _prepareProjectedLossWithPendingLock() internal {
        vm.prank(alice);
        jrt.redeem(120 ether, alice, alice);
        vm.warp(block.timestamp + 1);
        mtmStrategy.setTotalAssets(1_150 ether);
        vm.prank(address(jrt));
        cdo.updateAccounting();

        assertEq(accounting.jrtBaseNav(), 250 ether);
        assertEq(accounting.jrtNavProjected(), 150 ether);
        (uint256 junior, uint256 senior,) = accounting.totalAssetsCoverageT0();
        assertEq(junior, 150 ether);
        assertEq(senior, 1_000 ether);
        assertEq(jrt.totalAssetsRedeemable(), junior);
        (junior, senior) = cdo.totalAssetsUnlocked();
        assertEq(junior, 78 ether);
        assertEq(senior, 1_000 ether);
        assertEq(cdo.coverage(), 78_000);
        assertEq(jrt.quoteRedeem(130 ether, 0), 78 ether);
        assertEq(jrt.maxWithdraw(alice), 28 ether);
        assertEq(jrt.maxRedeem(alice), uint256(28 ether) * 250 ether / 150 ether);
    }

    function test_projectedLossBlocksRedeemingAllRemainingShares() public {
        _prepareProjectedLossWithPendingLock();
        (IStrataCDO.TExitMode mode,,) = cdo.calculateExitMode(address(jrt), alice, 78 ether);
        assertEq(uint256(mode), uint256(IStrataCDO.TExitMode.CoverageBlocked));
        vm.expectRevert(ITranche.UnlockedCoverageLimitExceeded.selector);
        vm.prank(alice);
        jrt.redeem(130 ether, alice, alice);
        assertEq(jrt.balanceOf(address(cooldown)), 120 ether);
    }

    function test_projectedLossBlocksWithdrawingAllRemainingAssets() public {
        _prepareProjectedLossWithPendingLock();
        vm.expectRevert(ITranche.UnlockedCoverageLimitExceeded.selector);
        vm.prank(alice);
        jrt.withdraw(78 ether, alice, alice);
        assertEq(jrt.balanceOf(address(cooldown)), 120 ether);
    }

    function test_projectedLossAllowsMaxWithdrawAndRedeemAtFloor() public {
        _prepareProjectedLossWithPendingLock();
        uint256 snapshot = vm.snapshotState();
        uint256 maxAssets = jrt.maxWithdraw(alice);
        vm.prank(alice);
        jrt.withdraw(maxAssets, alice, alice);
        assertEq(cdo.coverage(), 50_000);
        assertTrue(vm.revertToState(snapshot));
        uint256 maxShares = jrt.maxRedeem(alice);
        vm.prank(alice);
        jrt.redeem(maxShares, alice, alice);
        assertEq(cdo.coverage(), 50_000);
    }

    function _prepareValuationLossWithPendingLock() internal {
        vm.prank(alice);
        jrt.redeem(120 ether, alice, alice);
        // Isolate valuation loss: no time elapses and strategy assets remain unchanged.
        accounting.setValuationGracePeriod(0);
        cdo.setValuationKeeper(address(this));
        cdo.setValuationPrice(0.9e18);
        cdo.setActionStates(address(jrt), true, true);
        vm.prank(address(jrt));
        cdo.updateAccounting();

        assertEq(accounting.nav(), 1_250 ether);
        assertEq(accounting.jrtBaseNav(), 250 ether);
        assertEq(accounting.jrtNavProjected(), 250 ether);
        assertEq(accounting.srtBaseNav(), 1_000 ether);
        uint256 expectedSenior = uint256(1_000 ether) * 1e18 / 0.9e18;
        uint256 expectedJunior = 1_250 ether - expectedSenior;
        (uint256 junior, uint256 senior,) = accounting.totalAssetsCoverageT0();
        assertEq(junior, expectedJunior);
        assertEq(senior, expectedSenior);
        assertEq(jrt.totalAssetsRedeemable(), junior);
        // Valuation-only adjustments were already included in the old coverage basis.
        (uint256 oldJunior, uint256 oldSenior,) = accounting.totalAssetsT0();
        assertEq(junior, oldJunior);
        assertEq(senior, oldSenior);
        (uint256 unlockedJunior, uint256 unlockedSenior) = cdo.totalAssetsUnlocked();
        assertEq(unlockedJunior, junior - junior * 120 ether / 250 ether);
        assertEq(unlockedSenior, senior);
        assertApproxEqAbs(jrt.quoteRedeem(130 ether, 0), unlockedJunior, 1);
        assertGt(jrt.maxWithdraw(alice), 0);
        assertLt(jrt.maxRedeem(alice), 130 ether);
    }

    function test_valuationLossBlocksRedeemingAllRemainingShares() public {
        _prepareValuationLossWithPendingLock();
        uint256 assets = jrt.quoteRedeem(130 ether, 0);
        (IStrataCDO.TExitMode mode,,) = cdo.calculateExitMode(address(jrt), alice, assets);
        assertEq(uint256(mode), uint256(IStrataCDO.TExitMode.CoverageBlocked));
        vm.expectRevert(ITranche.UnlockedCoverageLimitExceeded.selector);
        vm.prank(alice);
        jrt.redeem(130 ether, alice, alice);
        assertEq(jrt.balanceOf(address(cooldown)), 120 ether);
    }

    function test_valuationLossBlocksWithdrawingAllRemainingAssets() public {
        _prepareValuationLossWithPendingLock();
        uint256 assets = jrt.quoteRedeem(130 ether, 0);
        vm.expectRevert(ITranche.UnlockedCoverageLimitExceeded.selector);
        vm.prank(alice);
        jrt.withdraw(assets, alice, alice);
        assertEq(jrt.balanceOf(address(cooldown)), 120 ether);
    }

    function test_valuationLossAllowsMaxWithdrawAndRedeemAtFloor() public {
        _prepareValuationLossWithPendingLock();
        uint256 snapshot = vm.snapshotState();
        uint256 maxAssets = jrt.maxWithdraw(alice);
        vm.prank(alice);
        jrt.withdraw(maxAssets, alice, alice);
        assertEq(cdo.coverage(), 50_000);
        assertTrue(vm.revertToState(snapshot));
        uint256 maxShares = jrt.maxRedeem(alice);
        vm.prank(alice);
        jrt.redeem(maxShares, alice, alice);
        assertEq(cdo.coverage(), 50_000);
    }

    function test_storedCoverageNavExcludesProjectedGains() public {
        vm.warp(block.timestamp + 1);
        mtmStrategy.setTotalAssets(1_350 ether);
        vm.prank(address(jrt));
        cdo.updateAccounting();
        // The gain also allocates yield to Senior; compare against the updated base NAV.
        assertGt(accounting.jrtNavProjected(), accounting.jrtBaseNav());
        (uint256 juniorBase, uint256 seniorBase,) = accounting.totalAssetsT0();
        (uint256 junior, uint256 senior,) = accounting.totalAssetsCoverageT0();
        assertEq(junior, juniorBase);
        assertEq(senior, seniorBase);
        assertEq(cdo.coverage(), juniorBase * 1_000_000 / seniorBase);
    }

    function test_floorGetterOnlyUsedForNonzeroJuniorLockRequests() public {
        vm.mockCallRevert(address(accounting), abi.encodeWithSignature("minimumJrtSrtRatio()"), bytes("FloorRead"));
        _assertMode(address(jrt), alice, 10 ether, 0);
        _assertMode(address(jrt), alice, 0, 0);
        vm.prank(alice);
        jrt.transfer(address(cooldown), 150 ether);
        _assertMode(address(jrt), alice, 0, 14 days);
        _assertMode(address(srt), bob, 10 ether, 14 days);
        (IStrataCDO.TExitMode mode,,) = cdo.calculateExitMode(address(jrt), address(cooldown), 150 ether);
        assertEq(uint256(mode), uint256(IStrataCDO.TExitMode.ERC4626));
        vm.expectRevert(bytes("FloorRead"));
        cdo.calculateExitMode(address(jrt), alice, 1 ether);
    }
}
