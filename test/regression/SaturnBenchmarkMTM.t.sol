// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test, console} from "forge-std/Test.sol";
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
            block.timestamp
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
}
