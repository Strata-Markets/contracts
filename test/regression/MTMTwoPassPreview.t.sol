// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockInsurancePool} from "../symbiotic/mocks/MockInsurancePool.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {AccessControlManager} from "../../contracts/governance/AccessControlManager.sol";
import {IStrataCDO} from "../../contracts/tranches/interfaces/IStrataCDO.sol";
import {IStrategy} from "../../contracts/tranches/interfaces/IStrategy.sol";
import {IAprPairFeed} from "../../contracts/tranches/interfaces/IAprPairFeed.sol";
import {RiskPremiumStatic} from
    "../../contracts/tranches/accounting/premium/RiskPremiumStatic.sol";
import {UD60x18} from "@prb/math/src/ud60x18/ValueType.sol";
import {RiskPremiumPower} from "../../contracts/tranches/accounting/premium/RiskPremiumPower.sol";

/// @notice Regression checks for two-pass preview and execution parity.
contract MTMTwoPassPreviewTest is Test {
    MTMAccounting a;
    uint256 settled;
    uint256 live;
    uint256 observed;
    uint256 rate = 1e18;
    int64 targetApr;
    int64 baseApr;
    bool benchmark;
    uint256 liveAt;
    MockInsurancePool pool;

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

    function _deploy(bool rates, bool mtm) internal {
        vm.warp(100 days);
        observed = block.timestamp;
        AccessControlManager acm = new AccessControlManager(address(this));
        acm.grantRole(keccak256("UPDATER_STRAT_CONFIG_ROLE"), address(this));
        a = MTMAccounting(
            address(
                new ERC1967Proxy(
                    address(new MTMAccounting(18, benchmark, true, rates, false, true, mtm)),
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
        a.setRiskModel(new RiskPremiumStatic(UD60x18.wrap(0.5e18)));
        pool = new MockInsurancePool();
        pool.setCapacity(100_000e18);
        a.setInsurancePool(pool);
        settled = 2000e18;
        live = settled;
        a.updateBalanceFlow(1000e18, 0, 1000e18, 0);
    }

    function _publish(uint256 first, uint256 second) internal {
        vm.warp(block.timestamp + 1 days);
        observed = block.timestamp;
        settled = first;
        live = first;
        vm.warp(block.timestamp + 1 hours);
        live = second;
    }

    function _views() internal view returns (uint256[6] memory v) {
        (v[0], v[1], v[2]) = a.totalAssets();
        (v[3], v[4], v[5]) = a.totalAssetsSettled();
        (uint256 jl, uint256 sl, uint256 js, uint256 ss) = a.totalAssetsLiveAndSettled();
        assertEq(jl, v[0], "combined Junior live");
        assertEq(sl, v[1], "combined Senior live");
        assertEq(js, v[3], "combined Junior settled");
        assertEq(ss, v[4], "combined Senior settled");
    }

    function _stateDigest() internal view returns (bytes32) {
        (int128 bought, uint128 losses) = a.srtBoughtProjection();
        bytes32 buckets = keccak256(abi.encode(a.nav(), a.jrtBaseNav(), a.jrtNavProjected(),
            a.srtBaseNav(), a.reserveNav(), a.underwriterFeeNav(), a.insuranceAmount(),
            a.srtInsuranceFundNav(), pool.capacity()));
        bytes32 projection = keccak256(abi.encode(a.srtPnLProjected(), a.srtPaidProjected(),
            bought, losses, a.srtPnLBenchmark(), a.srtProjectedPnLTime()));
        bytes32 indexes = keccak256(abi.encode(a.navTargetIndex(), a.srtTargetIndex(),
            a.benchmarkIndex(), a.indexTimestamp(), a.strategyRate(), a.feeWatermarkNav()));
        bytes32 time = keccak256(abi.encode(a.lastReconciliation(), a.lastAccrual(), a.epochStart(),
            a.srtNavTime(), a.navTime(), a.navTimeNet(), a.windowStartSrtNav(),
            a.windowNetFlows(), a.windowEnd()));
        return keccak256(abi.encode(buckets, projection, indexes, time));
    }

    function _compare() internal returns (uint256 preview, uint256 actual) {
        // Independent transition reference: execute the settled observation at its time,
        // then execute the newer mark at the final time, rather than copying preview reset math.
        uint256 snapshot = vm.snapshotState();
        uint256 executionTime = block.timestamp;
        uint256 finalLive = live;
        uint256 finalLiveAt = liveAt;
        vm.warp(observed);
        live = settled;
        liveAt = observed;
        a.updateAccounting();
        vm.warp(executionTime);
        live = finalLive;
        liveAt = finalLiveAt;
        a.updateAccounting();
        bytes32 expectedState = _stateDigest();
        uint256[6] memory expectedViews = _views();
        assertTrue(vm.revertToState(snapshot));

        uint256[6] memory beforeViews = _views();
        bytes32 beforeState = _stateDigest();
        _views();
        assertEq(_stateDigest(), beforeState, "previews do not mutate state or consume coverage");
        preview = beforeViews[1];
        a.updateAccounting();
        assertEq(_stateDigest(), expectedState, "two-pass state equals sequential checkpoints");
        actual = a.srtBaseNav();
        uint256[6] memory afterViews = _views();
        for (uint256 i; i < beforeViews.length; ++i) {
            assertApproxEqAbs(beforeViews[i], afterViews[i], 1, "live/settled NAV and reserve preview parity");
            assertEq(afterViews[i], expectedViews[i], "public views equal sequential checkpoints");
        }
        assertEq(
            a.jrtBaseNav() + a.srtBaseNav() + a.reserveNav() + a.underwriterFeeNav(),
            a.nav() + a.insuranceAmount(),
            "stored identity"
        );
    }

    function test_rateCheckpointRefreshedInSecondPassPreview() public {
        _deploy(true, true);
        _publish(2100e18, 2120e18);
        rate = 1.1e18;
        (uint256 preview, uint256 actual) = _compare();
        assertApproxEqAbs(preview, actual, 1, "preview matches execution");
        assertEq(a.strategyRate(), rate);
    }

    function test_dynamicPremiumUsesReconstructedNavAcrossBothPasses() public {
        _deploy(false, true);
        a.setRiskModel(new RiskPremiumPower(UD60x18.wrap(0.2e18), UD60x18.wrap(0.2e18), UD60x18.wrap(0.3e18)));
        _publish(2100e18, 2120e18);
        _compare();
        bytes32 state = _stateDigest();
        a.updateAccounting();
        assertEq(_stateDigest(), state, "repeated checkpoint preserves dynamic allocation");
    }

    function test_disabledMtmRespectedInTwoPassPreview() public {
        _deploy(false, false);
        _publish(2100e18, 2120e18);
        (uint256 preview, uint256 actual) = _compare();
        assertApproxEqAbs(preview, actual, 1, "preview matches execution");
        assertEq(a.srtPnLProjected(), 0);
    }

    function test_disabledMtmUsesFreshAprIndexesInSecondPass() public {
        targetApr = 80_000_000_000;
        baseApr = 100_000_000_000;
        _deploy(false, false);
        a.setReserveBps(0.1e18);
        _publish(2100e18, 2120e18);
        (uint256 preview, uint256 actual) = _compare();
        assertApproxEqAbs(preview, actual, 1, "APR starts at the reconciliation checkpoint");
        assertGt(a.srtPnLProjected(), 0, "APR projection remains enabled");
    }

    function test_floorRolloverRefreshedInSecondPassPreview() public {
        _deploy(false, true);
        a.setFloorRate(0.01e18);
        _publish(1980e18, 1900e18);
        (uint256 preview, uint256 actual) = _compare();
        assertApproxEqAbs(preview, actual, 1, "preview matches execution");
        assertEq(a.windowEnd(), observed + 1 days);
        assertEq(a.windowStartSrtNav(), 995e18, "floor anchors to first-pass Senior NAV");
        assertEq(actual, 985.05e18, "second pass uses rolled 1% floor");
    }

    function test_benchmarkRefreshWithOlderLiveMarkMtmEnabled() public {
        _benchmarkOlderMark(true);
    }

    function test_twoPassFloorBeforeAtAndAfterRollover() public {
        _deploy(false, true);
        a.setFloorRate(0.01e18);
        uint256 end = a.windowEnd();
        for (uint256 i; i < 3; ++i) {
            uint256 snapshot = vm.snapshotState();
            observed = end - 1 + i;
            settled = 1980e18;
            live = 1900e18;
            vm.warp(observed + 1 hours);
            _compare(); // Includes floor baseline/end/flows and all live and settled NAVs.
            if (observed < end) {
                assertEq(a.windowStartSrtNav(), 1000e18, "first pass cannot roll early");
                assertEq(a.windowEnd(), end);
            } else {
                assertEq(a.windowStartSrtNav(), 995e18, "second pass uses first-pass settled baseline");
                assertEq(a.windowEnd(), observed + 1 days);
                assertEq(a.srtBaseNav(), 985.05e18);
            }
            assertTrue(vm.revertToState(snapshot));
        }
    }

    function test_benchmarkRefreshWithOlderLiveMarkMtmDisabled() public {
        _benchmarkOlderMark(false);
    }

    function _benchmarkOlderMark(bool mtm) internal {
        benchmark = true;
        targetApr = 100_000_000_000;
        baseApr = 200_000_000_000;
        _deploy(false, mtm);
        _publish(2100e18, 2120e18);
        liveAt = block.timestamp;
        vm.warp(block.timestamp + 3 hours);
        // Compare against a run stopped at the live mark: accrual must continue after that mark.
        uint256 snapshot = vm.snapshotState();
        vm.warp(liveAt);
        a.updateAccounting();
        uint256 earlierBenchmark = a.srtPnLBenchmark();
        uint256 earlierIndex = a.benchmarkIndex();
        assertTrue(vm.revertToState(snapshot));
        _compare();
        assertGt(a.srtPnLBenchmark(), earlierBenchmark, "benchmark accrues beyond mark time");
        assertGt(a.benchmarkIndex(), earlierIndex);
        assertEq(a.indexTimestamp(), block.timestamp);
        assertEq(a.lastAccrual(), block.timestamp);
    }

    function test_aprRefreshWithOlderLiveMark() public {
        targetApr = 80_000_000_000;
        baseApr = 100_000_000_000;
        _deploy(false, false);
        _publish(2100e18, 2120e18);
        liveAt = block.timestamp;
        vm.warp(block.timestamp + 3 hours);
        uint256 snapshot = vm.snapshotState();
        vm.warp(liveAt);
        a.updateAccounting();
        int256 earlierProjection = a.srtPnLProjected();
        uint256 earlierIndex = a.srtTargetIndex();
        assertTrue(vm.revertToState(snapshot));
        _compare();
        assertGt(a.srtPnLProjected(), earlierProjection, "APR accrues beyond mark time");
        assertGt(a.srtTargetIndex(), earlierIndex);
        assertEq(a.indexTimestamp(), block.timestamp);
    }

    function test_feesSurviveSecondPassMtmEnabled() public { _fees(true); }
    function test_feesSurviveSecondPassMtmDisabled() public { _fees(false); }

    function _fees(bool mtm) internal {
        targetApr = 80_000_000_000;
        baseApr = 100_000_000_000;
        _deploy(false, mtm);
        a.setReserveBps(0.1e18);
        a.setUnderwriterFeeBps(0.2e18);
        _publish(2100e18, 2120e18);
        _compare();
        assertGt(a.reserveNav(), 0, "reserve fee actually booked");
        assertGt(a.underwriterFeeNav(), 0, "underwriter fee actually booked");
        assertEq(a.insuranceAmount(), 0);
        assertEq(pool.capacity(), 100_000e18);
    }

    function test_claimSurvivesSecondPassMtmEnabled() public { _claim(true); }
    function test_claimSurvivesSecondPassMtmDisabled() public { _claim(false); }

    function test_bookedFeesAndNewClaimAcrossBothPasses() public {
        _deploy(false, true);
        a.setReserveBps(0.1e18);
        a.setUnderwriterFeeBps(0.2e18);
        vm.warp(block.timestamp + 1 days);
        observed = block.timestamp;
        settled = 2100e18;
        live = settled;
        a.updateAccounting();
        uint256 fee = a.underwriterFeeNav();
        assertGt(fee, 0);
        assertGt(a.reserveNav(), 0);
        _publish(500e18, 480e18);
        _compare();
        assertEq(a.reserveNav(), 0, "loss consumes reserve");
        assertEq(a.underwriterFeeNav(), fee, "available insurance preserves fee bucket");
        assertGt(a.insuranceAmount(), 0);
        assertEq(100_000e18 - pool.capacity(), a.insuranceAmount());
    }

    function _claim(bool mtm) internal {
        _deploy(false, mtm);
        _publish(500e18, 480e18);
        _compare();
        assertGt(a.insuranceAmount(), 0, "first pass creates realized-loss claim");
        assertEq(100_000e18 - pool.capacity(), a.insuranceAmount(), "coverage booked only once");
        uint256 capacity = pool.capacity();
        uint256 claim = a.insuranceAmount();
        a.updateAccounting();
        assertEq(pool.capacity(), capacity, "unchanged checkpoint does not slash again");
        assertEq(a.insuranceAmount(), claim);
    }
}
