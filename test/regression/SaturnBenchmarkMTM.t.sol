// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {AccessControlManager} from "../../contracts/governance/AccessControlManager.sol";
import {IStrataCDO} from "../../contracts/tranches/interfaces/IStrataCDO.sol";
import {IStrategy} from "../../contracts/tranches/interfaces/IStrategy.sol";
import {IAprPairFeed} from "../../contracts/tranches/interfaces/IAprPairFeed.sol";
import {RiskPremiumStatic} from
    "../../contracts/tranches/accounting/premium/RiskPremiumStatic.sol";
import {UD60x18} from "@prb/math/src/ud60x18/ValueType.sol";

/// @notice Saturn policy: Junior earns underlying PnL and funds an 11% Senior benchmark.
contract SaturnBenchmarkMTMTest is Test {
    MTMAccounting a;
    uint256 settled;
    uint256 live;
    uint256 observed;
    uint256 rate = 1e18;
    int64 targetApr = 110_000_000_000;
    int64 baseApr = 500_000_000_000;
    uint256 liveAt;

    function latestRoundData() external view returns (IAprPairFeed.TRound memory) {
        return IAprPairFeed.TRound({
            aprTarget: targetApr,
            aprBase: baseApr,
            updatedAt: uint64(block.timestamp),
            answeredInRound: 1
        });
    }

    function strategy() external view returns (IStrategy) {
        return IStrategy(address(this));
    }

    function getRate() external view returns (uint256) {
        return rate;
    }

    function totalStrategyAssets() external view returns (uint256) {
        return live;
    }

    function totalStrategyAssets(uint256, uint256) external view returns (uint256) {
        return settled;
    }

    function totalStrategyAssetsSnapshot(uint256 latest, uint256 anchor)
        external
        view
        returns (uint256, uint256, uint256, uint256)
    {
        return (
            observed > anchor ? settled : latest,
            observed > anchor ? observed : anchor,
            live,
            liveAt == 0 ? block.timestamp : liveAt
        );
    }

    function setUp() public {
        vm.warp(100 days);
        observed = block.timestamp;
        AccessControlManager acm = new AccessControlManager(address(this));
        acm.grantRole(keccak256("UPDATER_STRAT_CONFIG_ROLE"), address(this));
        a = MTMAccounting(
            address(
                new ERC1967Proxy(
                    address(new MTMAccounting(18, true, true, false, false, true, true)),
                    abi.encodeWithSelector(
                        MTMAccounting.initialize.selector,
                        address(this),
                        address(acm),
                        IStrataCDO(address(this)),
                        IAprPairFeed(address(this))
                    )
                )
            )
        );
        a.setRiskModel(new RiskPremiumStatic(UD60x18.wrap(1e18)));
        settled = 2000e18;
        live = settled;
        a.updateBalanceFlow(1000e18, 0, 1000e18, 0);
    }

    function _expected(uint256 principal, uint256 elapsed) internal pure returns (uint256) {
        return principal + principal * (0.11e18 * elapsed / 365 days) / 1e18;
    }

    function _checkPreviewAndUpdate(uint256 expectedSenior, uint256 expectedJunior) internal {
        (uint256 junior, uint256 senior,) = a.totalAssets();
        assertApproxEqAbs(senior, expectedSenior, 10_000, "Senior earns only benchmark");
        assertApproxEqAbs(junior, expectedJunior, 10_000, "Junior earns underlying less benchmark");
        (, uint256 combinedSenior,,) = a.totalAssetsLiveAndSettled();
        assertEq(senior, combinedSenior, "both previews agree");
        a.updateAccounting();
        assertEq(a.srtBaseNav(), senior, "Senior preview matches execution");
        assertEq(a.jrtNavProjected(), junior, "Junior preview matches execution");
        assertEq(
            a.jrtBaseNav() + a.srtBaseNav() + a.reserveNav() + a.underwriterFeeNav(),
            a.nav() + a.insuranceAmount(),
            "stored conservation"
        );
        assertEq(a.insuranceAmount(), 0, "Junior funds benchmark without insurance");
    }

    function test_bothModesEnabledWithStaticSeniorApr() public view {
        assertTrue(a.useBenchmarkProjection());
        assertTrue(a.useMTMProjection());
        assertEq(a.aprSrt().unwrap(), 0.11e18, "50% base APR does not increase Senior APR");
        assertEq(a.riskPremiumModel().riskPremium(UD60x18.wrap(0.5e18)).unwrap(), 1e18);
    }

    function test_liveGainGoesToJuniorAndBenchmarkToSenior() public {
        vm.warp(block.timestamp + 1 days);
        live = 2100e18;
        uint256 senior = _expected(1000e18, 1 days);
        _checkPreviewAndUpdate(senior, live - senior);
        assertApproxEqAbs(a.srtPnLBenchmark(), senior - 1000e18, 10_000);
        assertApproxEqAbs(uint256(a.srtPnLProjected()), senior - 1000e18, 10_000);
        // Junior's real NAV funds Senior now; strategy gains are still unrealized.
        assertApproxEqAbs(a.jrtBaseNav(), 2000e18 - senior, 10_000);
        (, uint256 settledSenior,) = a.totalAssetsSettled();
        assertEq(settledSenior, 1000e18, "conservative redemption excludes unpaid projection");
    }

    function test_benchmarkAccruesWithoutAnyUnderlyingGain() public {
        vm.warp(block.timestamp + 12 hours);
        uint256 senior = _expected(1000e18, 12 hours);
        _checkPreviewAndUpdate(senior, 2000e18 - senior);
        assertEq(a.nav(), 2000e18, "no underlying gain or reconciliation required");
        assertGt(a.srtPnLBenchmark(), 0);
    }

    function test_liveLossDoesNotReduceHealthySeniorBenchmark() public {
        vm.warp(block.timestamp + 1 days);
        live = 1900e18;
        uint256 senior = _expected(1000e18, 1 days);
        _checkPreviewAndUpdate(senior, live - senior);
    }

    function _epoch(uint256 finalNav) internal {
        uint256 senior = 1000e18;
        uint256[3] memory marks = [uint256(2100e18), uint256(1900e18), uint256(2050e18)];
        for (uint256 i; i < marks.length; ++i) {
            vm.warp(block.timestamp + 1 days);
            live = marks[i];
            senior = _expected(senior, 1 days);
            _checkPreviewAndUpdate(senior, live - senior);
        }
        vm.warp(block.timestamp + 1 days);
        observed = block.timestamp;
        settled = finalNav;
        live = finalNav;
        senior = _expected(senior, 1 days);
        _checkPreviewAndUpdate(senior, finalNav - senior);
        assertEq(a.srtPnLProjected(), 0, "projection settled");
        assertEq(a.srtPnLBenchmark(), 0, "benchmark settled");
        assertApproxEqAbs(a.jrtBaseNav(), finalNav - senior, 10_000);
        (, uint256 settledSenior,) = a.totalAssetsSettled();
        assertEq(settledSenior, a.srtBaseNav(), "benchmark is now settled NAV");
    }

    function test_positiveEpochSettlesOnlyBenchmarkToSenior() public {
        _epoch(2200e18);
    }

    function test_negativeEpochStillPaysBenchmarkWhileJuniorCanFundIt() public {
        _epoch(1900e18);
    }

    function test_twoPassReconciliationThenLiveMark() public {
        vm.warp(block.timestamp + 1 days);
        observed = block.timestamp;
        settled = 2100e18;
        vm.warp(block.timestamp + 1 hours);
        live = 2150e18;
        uint256 settledSenior = _expected(1000e18, 1 days);
        uint256 senior = _expected(settledSenior, 1 hours);
        _checkPreviewAndUpdate(senior, live - senior);
        assertApproxEqAbs(uint256(a.srtPnLProjected()), senior - settledSenior, 10_000);
    }

    function test_performanceFeeIsTakenBeforeJuniorReceivesRemainder() public {
        a.setReserveBps(0.05e18);
        vm.warp(block.timestamp + 1 days);
        observed = block.timestamp;
        settled = 2100e18;
        live = settled;
        uint256 senior = _expected(1000e18, 1 days);
        _checkPreviewAndUpdate(senior, live - senior - 5e18);
        assertEq(a.reserveNav(), 5e18, "5% fee on 100 underlying gain");
    }

    struct Week {
        uint256 start;
        uint256 principal;
        uint256 entitlement;
        uint256 capital;
        uint256 apr;
    }

    function _weeklyCheckpoint(Week memory w, uint256 elapsed, int256 profit) internal {
        uint256 senior = w.principal + w.entitlement;
        w.entitlement += senior * (w.apr * elapsed / 365 days) / 1e18;
        senior = w.principal + w.entitlement;
        uint256 fee = profit > 0 ? uint256(profit) / 20 : 0;
        _checkPreviewAndUpdate(senior, live - senior - fee);
        assertApproxEqAbs(a.srtPnLBenchmark(), w.entitlement, 50_000, "only benchmark entitlement accumulates");
        assertApproxEqAbs(a.srtPnLProjected(), int256(w.entitlement), 50_000);
        assertEq(a.lastReconciliation(), w.start, "daily marks do not reconcile weekly strategy");
        assertEq(a.reserveNav(), 0, "performance fee is not booked before reconciliation");
        assertEq(a.underwriterFeeNav(), 0, "this fixture configures no underwriter fee");
    }

    function _weeklyFlows(Week memory w, uint256 day) internal {
        // CDO accounting hooks with explicit cash amounts; Tranche share pricing is tested separately.
        if (day == 2) {
            settled += 100e18;
            live += 100e18;
            w.capital += 100e18;
            a.updateBalanceFlow(100e18, 0, 0, 0);
        } else if (day == 3) {
            settled += 200e18;
            live += 200e18;
            w.capital += 200e18;
            w.principal += 200e18;
            a.updateBalanceFlow(0, 0, 200e18, 0);
        } else if (day == 4) {
            assertEq(a.updateBalanceFlow(0, 50e18, 0, 0), 0);
            settled -= 50e18;
            live -= 50e18;
            w.capital -= 50e18;
        } else if (day == 5) {
            // Conservative Senior redemption forfeits the exited fraction's unpaid benchmark.
            uint256 forfeited = w.entitlement * 100e18 / w.principal;
            w.entitlement -= forfeited;
            w.principal -= 100e18;
            assertEq(a.updateBalanceFlow(0, 0, 0, 100e18), 0);
            settled -= 100e18;
            live -= 100e18;
            w.capital -= 100e18;
        }
        assertApproxEqAbs(a.srtBaseNav(), w.principal + w.entitlement, 50_000, "flows preserve static-yield attribution");
        assertEq(a.nav(), w.capital, "cash flows excluded from strategy gain");
    }

    function _week(int256 finalProfit, bool changeApr) internal {
        a.setReserveBps(0.05e18);
        Week memory w = Week(block.timestamp, 1000e18, 0, 2000e18, 0.11e18);
        int256[6] memory marks = [int256(40e18), -20e18, 80e18, 0, -30e18, 120e18];
        for (uint256 day = 1; day <= 6; ++day) {
            // A daily observation, followed by a checkpoint halfway to the next observation.
            uint256 elapsed = day == 1 ? 1 days : 12 hours;
            vm.warp(w.start + day * 1 days);
            liveAt = block.timestamp;
            live = uint256(int256(w.capital) + marks[day - 1]);
            _weeklyCheckpoint(w, elapsed, marks[day - 1]);
            _weeklyFlows(w, day);
            if (changeApr && day == 3) {
                // Operational dividend-rate update; Saturn's base APR remains irrelevant to Senior.
                AccessControlManager(address(a.acm())).grantRole(keccak256("UPDATER_FEED_ROLE"), address(this));
                targetApr = 120_000_000_000;
                baseApr = 900_000_000_000;
                a.onAprChanged();
                w.apr = 0.12e18;
                assertEq(a.aprSrt().unwrap(), w.apr);
            }
            vm.warp(block.timestamp + 12 hours);
            _weeklyCheckpoint(w, 12 hours, marks[day - 1]);
            assertLt(liveAt, block.timestamp, "benchmark accrues between daily marks");
        }
        vm.warp(w.start + 7 days);
        observed = block.timestamp;
        liveAt = observed;
        settled = uint256(int256(w.capital) + finalProfit);
        live = settled;
        uint256 senior = w.principal + w.entitlement;
        w.entitlement += senior * (w.apr * 12 hours / 365 days) / 1e18;
        senior = w.principal + w.entitlement;
        uint256 fee = finalProfit > 0 ? uint256(finalProfit) / 20 : 0;
        _checkPreviewAndUpdate(senior, settled - senior - fee);
        assertEq(a.reserveNav(), fee, "fee applies only to underlying weekly gain");
        assertEq(a.lastReconciliation(), observed);
        assertEq(a.srtPnLBenchmark(), 0);
        assertEq(a.srtPnLProjected(), 0);
        // Net flows: +300 deposits -150 withdrawals. No part of economic strategy PnL goes to Senior.
        assertEq(int256(a.nav()) - int256(2150e18), finalProfit);
        assertApproxEqAbs(a.jrtBaseNav(), settled - w.principal - w.entitlement - fee, 50_000);
        a.updateAccounting();
        assertApproxEqAbs(a.srtBaseNav(), senior, 50_000, "weekly settlement cannot pay twice");
        // The next week immediately resumes continuous accrual from the settled Senior balance.
        vm.warp(block.timestamp + 12 hours);
        uint256 nextSenior = senior + senior * (w.apr * 12 hours / 365 days) / 1e18;
        _checkPreviewAndUpdate(nextSenior, live - nextSenior - fee);
    }

    function test_dailyMtmWeeklyGainWithDepositsAndExits() public { _week(200e18, false); }
    function test_dailyMtmWeeklyLossWithDepositsAndExits() public { _week(-100e18, false); }
    function test_operationalBenchmarkChangeDuringWeeklyEpoch() public { _week(200e18, true); }
}
