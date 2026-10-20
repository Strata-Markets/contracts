// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {MockERC20} from "../../contracts/test/MockERC20.sol";
import {MockK3Vault} from "../../contracts/test/k3/MockK3Vault.sol";
import {AccessControlManager} from "../../contracts/governance/AccessControlManager.sol";
import {StrataCDO} from "../../contracts/tranches/StrataCDO.sol";
import {Tranche} from "../../contracts/tranches/Tranche.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {AprPairFeed} from "../../contracts/tranches/oracles/AprPairFeed.sol";
import {IStrataCDO} from "../../contracts/tranches/interfaces/IStrataCDO.sol";
import {ITranche} from "../../contracts/tranches/interfaces/ITranche.sol";
import {IAccounting} from "../../contracts/tranches/interfaces/IAccounting.sol";
import {IStrategy} from "../../contracts/tranches/interfaces/IStrategy.sol";
import {IAprPairFeed} from "../../contracts/tranches/interfaces/IAprPairFeed.sol";
import {IUnstakeHandler} from "../../contracts/tranches/interfaces/cooldown/IUnstakeHandler.sol";
import {ERC20Cooldown} from "../../contracts/tranches/base/cooldown/ERC20Cooldown.sol";
import {UnstakeCooldown} from "../../contracts/tranches/base/cooldown/UnstakeCooldown.sol";
import {CooldownBase} from "../../contracts/tranches/base/cooldown/CooldownBase.sol";
import {ERC4626Strategy} from "../../contracts/tranches/strategies/base/ERC4626Strategy.sol";
import {IK3Vault} from "../../contracts/tranches/strategies/k3/IK3Vault.sol";
import {K3Strategy} from "../../contracts/tranches/strategies/k3/K3Strategy.sol";
import {K3CooldownRequestImpl} from
    "../../contracts/tranches/strategies/k3/K3CooldownRequestImpl.sol";
import {K3AprPairProvider} from "../../contracts/tranches/strategies/k3/K3AprPairProvider.sol";
import {IAccessControlManager} from "../../contracts/governance/interfaces/IAccessControlManager.sol";

contract K3StrategyTest is Test {
    MockERC20 asset;
    MockK3Vault vault;
    K3Strategy strategy;
    K3AprPairProvider provider;
    K3CooldownRequestImpl cooldownImpl;
    UnstakeCooldown unstake;
    ERC20Cooldown sharesCooldown;
    AccessControlManager acm;
    StrataCDO cdo;
    DYSAccounting accounting;
    Tranche junior;
    Tranche senior;
    address alice = address(0xA11CE);

    function setUp() public {
        vm.warp(10 days);
        asset = new MockERC20("USDC", 6);
        vault = new MockK3Vault();
        vault.initialize(asset, address(this));
        acm = new AccessControlManager(address(this));
        cdo = StrataCDO(
            _proxy(
                address(new StrataCDO(IERC20Metadata(address(asset)))),
                abi.encodeCall(StrataCDO.initialize, (address(this), address(acm)))
            )
        );
        sharesCooldown = ERC20Cooldown(
            _proxy(
                address(new ERC20Cooldown()),
                abi.encodeCall(CooldownBase.initialize, (address(this), address(acm)))
            )
        );
        unstake = UnstakeCooldown(
            _proxy(
                address(new UnstakeCooldown()),
                abi.encodeCall(CooldownBase.initialize, (address(this), address(acm)))
            )
        );
        strategy = K3Strategy(
            _proxy(
                address(new K3Strategy(IK3Vault(address(vault)))),
                abi.encodeCall(
                    K3Strategy.initialize,
                    (address(this), address(acm), cdo, sharesCooldown, unstake)
                )
            )
        );
        cooldownImpl = new K3CooldownRequestImpl(IK3Vault(address(vault)));
        // Match deployment conventions: UnstakeCooldown clones the configured beacon proxy.
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(cooldownImpl), address(this));
        BeaconProxy beaconProxy = new BeaconProxy(
            address(beacon),
            abi.encodeCall(K3CooldownRequestImpl.initialize, (address(0), address(0)))
        );
        address[] memory tokens = new address[](1);
        tokens[0] = address(vault);
        IUnstakeHandler[] memory handlers = new IUnstakeHandler[](1);
        handlers[0] = IUnstakeHandler(address(beaconProxy));
        unstake.setImplementations(tokens, handlers);
        acm.grantRole(keccak256("COOLDOWN_WORKER_ROLE"), address(strategy));
        acm.grantRole(keccak256("PAUSER_ROLE"), address(this));
        acm.grantRole(keccak256("UPDATER_STRAT_CONFIG_ROLE"), address(this));
        acm.grantRole(keccak256("UPDATER_FEED_ROLE"), address(this));
        provider = new K3AprPairProvider(IAccessControlManager(address(acm)));
        AprPairFeed feed = AprPairFeed(
            _proxy(
                address(new AprPairFeed()),
                abi.encodeCall(
                    AprPairFeed.initialize,
                    (address(this), address(acm), provider, 4 hours, "K3 APR")
                )
            )
        );
        accounting = DYSAccounting(
            _proxy(
                address(new DYSAccounting(6, false, true, false, true, true)),
                abi.encodeCall(DYSAccounting.initialize, (address(this), address(acm), cdo, feed))
            )
        );
        junior = _tranche("Junior");
        senior = _tranche("Senior");
        cdo.configure(accounting, strategy, junior, senior);
        cdo.setActionStates(address(junior), true, true);
        cdo.setActionStates(address(senior), true, true);
        strategy.setCooldowns(0, 0);
        asset.mint(address(this), 1_000_000e6);
        asset.approve(address(strategy), type(uint256).max);
        asset.approve(address(junior), type(uint256).max);
        asset.approve(address(senior), type(uint256).max);
        vault.approve(address(strategy), type(uint256).max);
    }

    function testPendingDepositsAreIncludedWithoutDoubleCounting() public {
        _deposit(100e6);
        _deposit(50e6);
        assertEq(strategy.totalAssets(), 150e6);
        assertEq(strategy.totalAssets(0, 0), 150e6);
        assertEq(vault.balanceOf(address(strategy)), 0);
        assertEq(vault.pendingDepositRequest(1, address(strategy)), 150e6);
        _settle(0);
        assertEq(strategy.totalAssets(), 150e6);
        _finalizeDeposits();
        assertEq(strategy.pendingAssets(), 0);
        assertEq(vault.balanceOf(address(strategy)), 150e6);
        assertEq(strategy.totalAssets(), 150e6);
        _finalizeDeposits();
        assertEq(strategy.totalAssets(), 150e6);
    }

    function testDepositFinalizesAllSettledEpochsAndKeepsPendingEpoch() public {
        _deposit(100e6);
        vault.closeEpoch();
        _deposit(200e6);
        vault.settleEpoch(1, 0);
        _settle(100e6);
        // Both prior epochs remain unclaimed until the next action.
        assertEq(strategy.pendingAssets(), 300e6);
        _deposit(50e6);
        assertEq(vault.balanceOf(address(strategy)), 300e6);
        assertEq(strategy.pendingAssets(), 50e6);
        assertEq(strategy.totalAssets(), 350e6);
    }

    function testSharesDepositFinalizesClaims() public {
        asset.approve(address(vault), 10e6);
        vault.requestDeposit(10e6, address(this), address(this));
        _settle(0);
        vault.deposit(10e6, address(this));
        _deposit(100e6);
        _settle(10e6);
        vm.prank(address(cdo));
        strategy.deposit(address(junior), address(vault), 10e6, 10e6, address(this));
        assertEq(strategy.pendingAssets(), 0);
        assertEq(strategy.totalAssets(), 110e6);
        assertEq(strategy.lastObservedEpochId(), 2);
    }

    function testWithdrawFinalizesDepositsAndRequestsAsyncRedeem() public {
        _deposit(100e6);
        _settle(0);
        _withdraw(40e6, false);
        assertEq(strategy.pendingAssets(), 0);
        assertEq(strategy.totalAssets(), 60e6);
        assertEq(asset.balanceOf(alice), 0);
        (, IUnstakeHandler handler) = unstake.activeRequests(address(vault), alice, 0);
        assertEq(vault.pendingRedeemRequest(2, address(handler)), 40e6);
        vm.warp(block.timestamp + 2);
        vm.expectRevert();
        unstake.finalize(vault, alice);
        _settle(100e6);
        assertEq(unstake.finalize(vault, alice), 40e6);
        assertEq(asset.balanceOf(alice), 40e6);
        assertFalse(K3CooldownRequestImpl(address(handler)).pending());
    }

    function testSkipCooldownOverloadStillUsesAsyncUnstake() public {
        _deposit(100e6);
        _settle(0);
        _withdraw(25e6, true);
        assertEq(asset.balanceOf(alice), 0);
        assertEq(strategy.totalAssets(), 75e6);
        _settle(100e6);
        vm.warp(block.timestamp + 2);
        assertEq(unstake.finalize(vault, alice), 25e6);
    }

    function testDirectShareWithdrawalFinalizesClaims() public {
        _deposit(100e6);
        _settle(0);
        vm.prank(address(cdo));
        strategy.withdraw(address(junior), address(vault), 30e6, 30e6, alice, alice);
        assertEq(vault.balanceOf(alice), 30e6);
        assertEq(strategy.lastObservedEpochId(), 1);
        assertEq(strategy.totalAssets(), 70e6);
        assertEq(strategy.pendingAssets(), 0);
    }

    function testReserveWithdrawalFinalizesClaims() public {
        _deposit(100e6);
        _settle(0);
        vm.prank(address(cdo));
        strategy.reduceReserve(address(asset), 20e6, alice);
        assertEq(strategy.pendingAssets(), 0);
        assertEq(strategy.totalAssets(), 80e6);
        assertEq(strategy.lastObservedEpochId(), 0);
        _settle(100e6);
        vm.warp(block.timestamp + 2);
        assertEq(unstake.finalize(vault, alice), 20e6);
    }

    function testMergedEpochsCannotPrematurelyPoolProxyAndProxyCanBeReused() public {
        _deposit(100e6);
        _settle(0);
        _withdraw(20e6, false);
        (, IUnstakeHandler handler) = unstake.activeRequests(address(vault), alice, 0);
        _settle(100e6);
        // Same timestamp makes UnstakeCooldown merge this request into the existing proxy.
        _withdraw(30e6, false);
        assertEq(K3CooldownRequestImpl(address(handler)).pendingShares(), 50e6);
        vm.warp(block.timestamp + 2);
        vm.expectRevert();
        unstake.finalize(vault, alice);
        assertEq(asset.balanceOf(alice), 0);
        assertEq(vault.claimableRedeemRequest(2, address(handler)), 20e6);
        assertEq(K3CooldownRequestImpl(address(handler)).pendingShares(), 50e6);
        _settle(80e6);
        assertEq(unstake.finalize(vault, alice), 50e6);
        assertEq(asset.balanceOf(alice), 50e6);
        _withdraw(10e6, false);
        (, IUnstakeHandler reused) = unstake.activeRequests(address(vault), alice, 0);
        assertEq(address(reused), address(handler));
        _settle(50e6);
        vm.warp(block.timestamp + 2);
        assertEq(unstake.finalize(vault, alice), 10e6);
        assertEq(asset.balanceOf(alice), 60e6);
    }

    function testPendingLiquidityCannotBeWithdrawnBeforeSettlement() public {
        _deposit(100e6);
        vm.expectRevert();
        vm.prank(address(cdo));
        strategy.withdraw(address(junior), address(asset), 10e6, 10e6, alice, alice);
        assertEq(strategy.pendingAssets(), 100e6);
        assertEq(strategy.totalAssets(), 100e6);
    }

    function testSettlementRoundingAndChangedNav() public {
        _deposit(100e6);
        _settle(0);
        _deposit(50e6); // Claims the first epoch, then requests the second.
        _settle(200e6);
        _finalizeDeposits();
        assertEq(strategy.pendingAssets(), 0);
        assertEq(strategy.totalAssets(), vault.convertToAssets(vault.balanceOf(address(strategy))));
        assertApproxEqAbs(strategy.totalAssets(), 250e6, 3);
    }

    function testZeroShareDepositClaimIsConsumed() public {
        _deposit(1);
        _settle(0);
        _deposit(1);
        _settle(1_000e6);
        assertEq(vault.maxMint(address(strategy)), 0);
        _finalizeDeposits();
        assertEq(strategy.pendingAssets(), 0);
        assertEq(vault.maxDeposit(address(strategy)), 0);
    }

    function testAuthorizationAndPauseChecks() public {
        vm.expectRevert();
        strategy.deposit(address(junior), address(asset), 1e6, 1e6, address(this));
        vm.expectRevert();
        strategy.withdraw(address(junior), address(asset), 1e6, 1e6, alice, alice);
        strategy.setTokenConfig(
            address(asset), ERC4626Strategy.TTokenConfig(true, true, false, false)
        );
        vm.expectRevert();
        vm.prank(address(cdo));
        strategy.deposit(address(junior), address(asset), 1e6, 1e6, address(this));
        assertEq(strategy.pendingAssets(), 0);
        vm.expectRevert();
        vm.prank(address(cdo));
        strategy.withdraw(address(junior), address(asset), 1e6, 1e6, alice, alice);
        vm.expectRevert();
        strategy.initialize(address(this), address(acm), cdo, sharesCooldown, unstake);
    }

    function testCooldownAuthorizationAndReceiverBinding() public {
        _deposit(100e6);
        _settle(0);
        _withdraw(10e6, false);
        (, IUnstakeHandler handler) = unstake.activeRequests(address(vault), alice, 0);
        vm.expectRevert("NotAuthorized");
        handler.finalize();
        vm.expectRevert("NotAuthorized");
        handler.request(address(this));
        vm.expectRevert("ReceiverChanged");
        vm.prank(address(unstake));
        handler.request(address(this));
        vm.expectRevert();
        handler.initialize(address(this), address(this));
    }

    function testDYSAccountingTrancheDepositAndRedeem() public {
        junior.deposit(100e6, address(this));
        assertEq(address(cdo.accounting()), address(accounting));
        assertEq(junior.totalAssets(), 100e6);
        assertEq(strategy.totalAssets(), 100e6);
        _settle(0);
        junior.withdraw(40e6, alice, address(this));
        assertEq(strategy.totalAssets(), 60e6);
        assertEq(junior.totalAssets(), 60e6);
        _settle(100e6);
        vm.warp(block.timestamp + 2);
        assertEq(unstake.finalize(vault, alice), 40e6);
    }

    function testRedeemPaysSettlementValueAfterLoss() public {
        _deposit(100e6);
        _settle(0);
        _withdraw(40e6, false);
        (, IUnstakeHandler handler) = unstake.activeRequests(address(vault), alice, 0);
        _settle(50e6);
        uint256 expected = vault.maxWithdraw(address(handler));
        vm.warp(block.timestamp + 2);
        assertEq(unstake.finalize(vault, alice), expected);
        assertEq(asset.balanceOf(alice), expected);
        assertApproxEqAbs(expected, 20e6, 1);
    }

    function testZeroAssetRedeemClaimCompletes() public {
        _deposit(100e6);
        _settle(0);
        _withdraw(1, false);
        _settle(1);
        vm.warp(block.timestamp + 2);
        assertEq(unstake.finalize(vault, alice), 0);
        assertEq(asset.balanceOf(alice), 0);
        assertEq(unstake.balanceOf(vault, alice).totalRequests, 0);
    }

    function testFuzzPendingToSharesPreservesNav(uint96 first, uint96 second) public {
        uint256 firstAmount = bound(uint256(first), 1, 100_000e6);
        uint256 secondAmount = bound(uint256(second), 1, 100_000e6);
        _deposit(firstAmount);
        vault.closeEpoch();
        _deposit(secondAmount);
        vault.settleEpoch(1, 0);
        _settle(firstAmount);
        assertEq(strategy.totalAssets(), firstAmount + secondAmount);
        _finalizeDeposits();
        assertEq(strategy.totalAssets(), firstAmount + secondAmount);
        assertEq(strategy.pendingAssets(), 0);
    }

    function testEpochTrackingDistinguishesClosingFromSettlement() public {
        assertEq(strategy.latestSettledEpochId(), 0);
        assertEq(strategy.lastObservedEpochId(), 0);
        _deposit(100e6);
        vault.closeEpoch();
        assertEq(strategy.latestSettledEpochId(), 0);
        _deposit(10e6);
        assertEq(strategy.lastObservedEpochId(), 0);
        vault.settleEpoch(1, 0);
        assertEq(strategy.latestSettledEpochId(), 1);
        assertEq(strategy.lastObservedEpochId(), 0);
        _finalizeDeposits();
        assertEq(strategy.lastObservedEpochId(), 0);
        _deposit(10e6);
        assertEq(strategy.lastObservedEpochId(), 1);
        _settle(100e6);
        assertEq(strategy.latestSettledEpochId(), 2);
        assertEq(strategy.lastObservedEpochId(), 1);
        _withdraw(10e6, false);
        assertEq(strategy.lastObservedEpochId(), 2);
        _settle(120e6);
        _withdraw(10e6, true);
        assertEq(strategy.lastObservedEpochId(), 3);
    }

    function testSameEpochDonationThresholdBoundary() public {
        _prepareObservedEpoch();
        uint256 timestamp = block.timestamp;
        vm.warp(timestamp + 365 days);
        vault.transfer(address(strategy), 1e6 - 1);
        assertEq(strategy.totalAssets(200e6, timestamp), 200e6);
        vault.transfer(address(strategy), 1);
        // Exactly 50 bps annualized remains below the strict "greater than" gate.
        assertEq(strategy.totalAssets(), 201e6);
        assertEq(strategy.totalAssets(200e6, timestamp), 200e6);
        vault.transfer(address(strategy), 1);
        assertEq(strategy.totalAssets(200e6, timestamp), 201e6 + 1);
        assertEq(strategy.lastObservedEpochId(), 1);
    }

    function testAprThresholdScalesWithElapsedTime() public {
        _prepareObservedEpoch();
        uint256 timestamp = block.timestamp;
        vault.transfer(address(strategy), 500_000);
        vm.warp(timestamp + 365 days / 2);
        assertEq(strategy.totalAssets(200e6, timestamp), 200e6);
        vm.warp(timestamp + 365 days / 2 - 1);
        assertEq(strategy.totalAssets(200e6, timestamp), 200_500_000);
    }

    function testNewSettlementBypassesAprFilterButClosingDoesNot() public {
        _prepareObservedEpoch();
        uint256 timestamp = block.timestamp;
        vm.warp(timestamp + 365 days);
        vault.transfer(address(strategy), 1);
        assertEq(strategy.totalAssets(200e6, timestamp), 200e6);
        (uint40 epoch,) = vault.closeEpoch();
        assertEq(strategy.latestSettledEpochId(), 1);
        assertEq(strategy.totalAssets(200e6, timestamp), 200e6);
        vault.settleEpoch(epoch, vault.totalAssets());
        assertEq(strategy.latestSettledEpochId(), 2);
        assertEq(strategy.totalAssets(200e6, timestamp), 200e6 + 1);
        assertEq(strategy.lastObservedEpochId(), 1);
    }

    function testSameEpochLossIsNotFiltered() public {
        _prepareObservedEpoch();
        uint256 timestamp = block.timestamp;
        vm.warp(timestamp + 365 days);
        vm.prank(address(strategy));
        vault.transfer(alice, 1);
        assertEq(strategy.totalAssets(200e6, timestamp), 200e6 - 1);
    }

    function testMissingAprBaselineReturnsLiveNav() public {
        _prepareObservedEpoch();
        vault.transfer(address(strategy), 1);
        assertEq(strategy.totalAssets(0, block.timestamp - 1), 200e6 + 1);
        assertEq(strategy.totalAssets(200e6, block.timestamp), 200e6 + 1);
        assertEq(strategy.totalAssets(200e6, block.timestamp + 1), 200e6 + 1);
    }

    function testDYSIgnoresSmallDonationAcrossOrdinaryDeposits() public {
        _prepareObservedEpoch();
        uint256 anchor = accounting.lastReconciliation();
        vm.warp(block.timestamp + 365 days);
        vault.transfer(address(strategy), 100);
        vm.prank(address(junior));
        cdo.updateAccounting();
        assertEq(accounting.nav(), 200e6);
        assertEq(accounting.lastReconciliation(), anchor);
        junior.deposit(1e6, address(this));
        assertEq(accounting.nav(), 201e6);
        assertEq(accounting.lastReconciliation(), anchor);
        assertEq(strategy.totalAssets(), 201e6 + 100);
        vm.warp(block.timestamp + 1);
        vm.prank(address(junior));
        cdo.updateAccounting();
        assertEq(accounting.nav(), 201e6);
        assertEq(accounting.lastReconciliation(), anchor);
        assertEq(strategy.lastObservedEpochId(), 1);
    }

    function testDYSRecognizesMeaningfulDonationWithoutObservingEpoch() public {
        _prepareObservedEpoch();
        vm.warp(block.timestamp + 365 days);
        vault.transfer(address(strategy), 2e6);
        vm.prank(address(junior));
        cdo.updateAccounting();
        assertEq(accounting.nav(), 202e6);
        assertEq(accounting.lastReconciliation(), block.timestamp);
        assertEq(strategy.lastObservedEpochId(), 1);
    }

    function testRevertedDepositDoesNotObserveNewEpoch() public {
        _prepareObservedEpoch();
        _settle(vault.totalAssets());
        assertEq(strategy.latestSettledEpochId(), 2);
        strategy.setTokenConfig(
            address(asset), ERC4626Strategy.TTokenConfig(true, false, false, false)
        );
        vm.expectRevert();
        vm.prank(address(cdo));
        strategy.deposit(address(junior), address(asset), 1e6, 1e6, address(this));
        assertEq(strategy.lastObservedEpochId(), 1);
    }

    function _prepareObservedEpoch() internal {
        asset.approve(address(vault), 100e6);
        vault.requestDeposit(100e6, address(this), address(this));
        junior.deposit(199e6, address(this));
        _settle(0);
        vault.deposit(100e6, address(this));
        junior.deposit(1e6, address(this));
        assertEq(strategy.lastObservedEpochId(), 1);
        assertEq(strategy.totalAssets(), 200e6);
        assertEq(accounting.nav(), 200e6);
    }

    function testAprPairIsZero() public view {
        (int64 target, int64 base, uint64 timestamp) = provider.getAprPair();
        assertEq(target, 0);
        assertEq(base, 0);
        assertEq(provider.getAPRbase(), 0);
        assertEq(timestamp, block.timestamp);
        (target, base,) = provider.getAprPairProjected();
        assertEq(target, 0);
        assertEq(base, 0);
    }

    function testMarketUsesConservativeRedemptionPrice() public view {
        assertTrue(accounting.useConservativeRedemptionPrice());
        assertTrue(junior.useConservativeRedemptionPrice());
        assertTrue(senior.useConservativeRedemptionPrice());
    }

    /// baseAPR drives the DYS projection: the PPS rises between K3 settlements while the
    /// K3 NAV is flat, so a mid-epoch deposit gets fewer shares. baseAPRProjected is UI-only.
    function testBaseAprRaisesPriceForMidEpochDeposits() public {
        junior.deposit(100e6, address(this));
        senior.deposit(100e6, address(this));
        _setBaseAprs(0.1e12, 0.2e12);

        uint256 juniorSharesBefore = junior.previewDeposit(10e6);
        uint256 seniorSharesBefore = senior.previewDeposit(10e6);
        vm.warp(block.timestamp + 30 days);

        assertEq(strategy.totalAssets(), 200e6, "K3 NAV unchanged mid-epoch");
        assertGt(junior.totalAssets(), 100e6, "Junior projected NAV grows");
        assertGt(senior.totalAssets(), 100e6, "Senior projected NAV grows");
        assertLt(junior.previewDeposit(10e6), juniorSharesBefore, "Junior deposit pays projected price");
        assertLt(senior.previewDeposit(10e6), seniorSharesBefore, "Senior deposit pays projected price");

        // Projection follows the conservative baseAPR: the total projected gain is
        // 200e6 * 10% * 30/365 (no performance fee in this setup).
        uint256 tvl = 200e6;
        uint256 expectedGain = tvl * 30 days * 0.1e12 / (365 days * 1e12);
        assertApproxEqAbs(junior.totalAssets() + senior.totalAssets(), 200e6 + expectedGain, 2);
    }

    /// Redemptions pay the unprojected price; the unpaid Senior projection goes back to Juniors.
    function testConservativeRedemptionPaysUnprojectedPrice() public {
        junior.deposit(100e6, address(this));
        senior.deposit(100e6, address(this));
        _settle(0);
        _setBaseAprs(0.1e12, 0.2e12);
        vm.warp(block.timestamp + 30 days);

        uint256 half = senior.balanceOf(address(this)) / 2;
        uint256 projectedValue = senior.convertToAssets(half);
        uint256 redeemValue = senior.previewRedeem(half);
        assertGt(projectedValue, redeemValue + 1, "projection excluded from exits");
        assertApproxEqAbs(redeemValue, 50e6, 2, "Senior exits at unprojected NAV");
        assertApproxEqAbs(cdo.totalAssetsUnprojected(address(junior)), 100e6, 2);

        uint256 juniorProjectedBefore = junior.totalAssets();
        senior.redeem(half, alice, address(this));
        (, IUnstakeHandler handler) = unstake.activeRequests(address(vault), alice, 0);
        assertApproxEqAbs(vault.convertToAssets(K3CooldownRequestImpl(address(handler)).pendingShares()), redeemValue, 2);
        // Only the unprojected value leaves: real NAV drops by exactly redeemValue.
        uint256 realAfter = cdo.totalAssetsUnprojected(address(junior)) + cdo.totalAssetsUnprojected(address(senior));
        assertApproxEqAbs(realAfter, 200e6 - redeemValue, 2, "real value out = unprojected price");
        assertApproxEqAbs(strategy.totalAssets(), 200e6 - redeemValue, 2);
        // The exit's unpaid projection goes back to Junior real NAV; Juniors do not fund the exit.
        assertApproxEqAbs(cdo.totalAssetsUnprojected(address(junior)), 100e6, 2);
        assertEq(junior.totalAssets(), juniorProjectedBefore);
    }

    /// If baseAPR overestimates K3's realized yield, reconciliation unwinds the projection for both
    /// tranches and splits the realized PnL. Mid-epoch depositors who paid the projected price lose
    /// value, which is why baseAPR has to be conservative.
    function testOverOptimisticBaseAprIsTruedUpAtSettlement() public {
        junior.deposit(100e6, address(this));
        senior.deposit(100e6, address(this));
        _settle(0);
        _finalizeDeposits();
        _setBaseAprs(0.1e12, 0.2e12);
        vm.warp(block.timestamp + 30 days);

        // A mid-epoch Junior deposit pays the projected price.
        address bob = address(0xB0B);
        asset.mint(bob, 10e6);
        vm.startPrank(bob);
        asset.approve(address(junior), 10e6);
        junior.deposit(10e6, bob);
        vm.stopPrank();

        uint256 juniorProjected = junior.totalAssets();
        uint256 seniorProjected = senior.totalAssets();
        assertGt(juniorProjected + seniorProjected, 210e6 + 1e6, "projected ~0.82% over 30 days");

        // K3 settles with a 0.1% real gain on the invested 200e6, well below the projection.
        // Bob's 10e6 is still a pending request, so it stays at par.
        _settle(200.2e6);
        accounting.onAprChanged();

        uint256 realNav = strategy.totalAssets();
        assertApproxEqAbs(realNav, 210.2e6, 1);
        assertApproxEqAbs(junior.totalAssets() + senior.totalAssets(), realNav, 2, "trued up to the real NAV");
        assertLt(junior.totalAssets(), juniorProjected, "Junior projection unwound");
        assertLt(senior.totalAssets(), seniorProjected, "Senior projection unwound");
        assertGe(senior.totalAssets(), 100e6, "Seniors keep principal");
        assertLt(junior.convertToAssets(junior.balanceOf(bob)), 10e6, "mid-epoch depositor overpaid");
    }

    function _setBaseAprs(int64 baseApr, int64 baseAprProjected) internal {
        provider.setBaseAPR(baseApr);
        provider.setBaseAPRProjected(baseAprProjected);
        accounting.onAprChanged();
    }

    function _finalizeDeposits() internal {
        // Trigger finalization through an authorized action without changing holdings.
        vm.prank(address(cdo));
        strategy.reduceReserve(address(vault), 0, address(this));
    }

    function _deposit(uint256 amount) internal {
        vm.prank(address(cdo));
        assertEq(
            strategy.deposit(address(junior), address(asset), amount, amount, address(this)), amount
        );
    }

    function _withdraw(uint256 amount, bool skip) internal {
        vm.prank(address(cdo));
        if (skip) {
            strategy.withdraw(address(junior), address(asset), amount, amount, alice, alice, true);
        } else {
            strategy.withdraw(address(junior), address(asset), amount, amount, alice, alice);
        }
    }

    function _settle(uint256 nav) internal {
        (uint40 epoch,) = vault.closeEpoch();
        // The mock smart account holds assets released by earlier settlements.
        asset.transfer(address(vault), asset.balanceOf(address(this)));
        vault.settleEpoch(epoch, nav);
    }

    function _proxy(address implementation, bytes memory data) internal returns (address) {
        return address(new ERC1967Proxy(implementation, data));
    }

    function _tranche(string memory name) internal returns (Tranche) {
        return Tranche(
            _proxy(
                address(new Tranche(true)),
                abi.encodeCall(
                    Tranche.initialize, (address(this), address(acm), name, name, asset, cdo)
                )
            )
        );
    }
}
