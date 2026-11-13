// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {BoughtProjectionTestLib} from "../utils/BoughtProjectionTestLib.sol";

interface IYieldSourceState {
    function strategyRate() external view returns (uint256);
    function srtPnLBenchmark() external view returns (uint256);
    function srtPaidProjected() external view returns (uint256);
}

/// @notice ACC-02: independent rate entitlement and benchmark entitlement are not strategy capital.
abstract contract ProjectionYieldSourceBase is StoredNavFixture {
    function _conservative() internal pure virtual returns (bool);
    function _rates() internal pure virtual returns (bool);
    function _benchmark() internal pure virtual returns (bool);

    function _implementation() internal override returns (address) {
        if (_isMtm()) {
            return address(new MTMAccounting(18, _benchmark(), true, _rates(), true, _conservative(), true));
        }
        return address(new DYSAccounting(18, _benchmark(), true, _rates(), true, _conservative()));
    }

    function _settleNow(uint256 value) internal {
        settled = value;
        live = value;
        observed = block.timestamp;
        _checkpoint();
        assertEq(a.srtPnLProjected(), 0, "settlement clears projection");
        assertEq(IYieldSourceState(address(a)).srtPaidProjected(), 0, "settlement clears paid projection");
        assertEq(IYieldSourceState(address(a)).srtPnLBenchmark(), 0, "settlement clears benchmark tracker");
        BoughtProjectionTestLib.Projection memory bought = BoughtProjectionTestLib.read(address(a));
        assertEq(bought.net, 0, "settlement clears purchased net");
        assertEq(bought.losses, 0, "settlement clears purchased losses");
    }

    function _assertOriginalAllocation() internal view {
        uint256 paid = IYieldSourceState(address(a)).srtPaidProjected();
        int256 embedded = a.srtPnLProjected() - int256(paid);
        assertEq(int256(a.srtBaseNav()) - embedded, 1000e18, "original Senior allocation reconstructed");
        assertEq(int256(a.jrtBaseNav()) + embedded, 1000e18, "original Junior allocation reconstructed");
        (uint256 junior, uint256 senior,) = a.totalAssetsSettled();
        assertEq(junior, 1000e18, "settled Junior excludes projection");
        assertEq(senior, 1000e18, "settled Senior excludes projection");
        _assertConservation("yield-source conservation");
    }
}

abstract contract RateProjectionTests is ProjectionYieldSourceBase {
    function _rates() internal pure override returns (bool) { return true; }
    function _benchmark() internal pure override returns (bool) { return false; }

    function test_rateGainIsIndependentOfTotalStrategyGain() public {
        assertEq(IYieldSourceState(address(a)).strategyRate(), 1e18);
        vm.warp(block.timestamp + 1 days);
        reportedRate = 1.02e18;
        _settleNow(2100e18);
        // 1,000 Senior capital * 2% source growth * 50% participation = 10, not 25.
        assertEq(a.srtBaseNav(), 1010e18, "Senior earns rate-based gain");
        assertEq(a.jrtBaseNav(), 1090e18, "Junior receives remaining actual strategy gain");
        assertEq(IYieldSourceState(address(a)).strategyRate(), reportedRate, "rate checkpoint refreshed");
    }

    function test_flatRateAllocatesStrategyGainToJunior() public {
        vm.warp(block.timestamp + 1 days);
        _settleNow(2100e18);
        assertEq(a.srtBaseNav(), 1000e18, "strategy gain alone does not earn Senior rate gain");
        assertEq(a.jrtBaseNav(), 1100e18);
    }

    function test_JuniorFundsRateEntitlementBeyondActualGain() public {
        vm.warp(block.timestamp + 1 days);
        reportedRate = 1.02e18;
        _settleNow(2001e18);
        assertEq(a.srtBaseNav(), 1010e18);
        assertEq(a.jrtBaseNav(), 991e18, "Junior funds nine beyond the one actual gain");
        assertEq(a.insuranceAmount(), 0, "adequate Junior capital funds entitlement");
    }

    function test_negativeRateWithPositiveStrategyPnl() public {
        a.setFloorRate(0.01e18);
        vm.warp(block.timestamp + 1 days);
        reportedRate = 0.99e18;
        _settleNow(2100e18);
        assertEq(a.srtBaseNav(), 995e18, "rate loss determines Senior allocation");
        assertEq(a.jrtBaseNav(), 1105e18, "Junior receives strategy gain and Senior rate loss");
    }

    function test_rateCheckpointPreventsReusingPriorEpochGrowth() public {
        vm.warp(block.timestamp + 1 days);
        reportedRate = 1.02e18;
        _settleNow(2100e18);
        vm.warp(block.timestamp + 1 days);
        _settleNow(2200e18);
        assertEq(a.srtBaseNav(), 1010e18, "unchanged rate adds no second-epoch gain");
        vm.warp(block.timestamp + 1 days);
        reportedRate = 1.0404e18; // Another 2%, relative to the refreshed 1.02 checkpoint.
        _settleNow(2300e18);
        assertEq(a.srtBaseNav(), 1020.1e18, "only incremental rate growth counted");
    }

    function test_projectionAndPurchasesDoNotIncreaseRateExposure() public {
        vm.warp(block.timestamp + 12 hours);
        reportedRate = 1.01e18;
        if (_isMtm()) { live = 2100e18; }
        _checkpoint();
        assertGt(a.srtPnLProjected(), 0);
        _assertOriginalAllocation();
        uint256 snapshot = vm.snapshotState();
        vm.warp(block.timestamp + 12 hours);
        reportedRate = 1.02e18;
        _settleNow(2100e18);
        uint256 controlSenior = a.srtBaseNav();
        uint256 controlJunior = a.jrtBaseNav();
        assertEq(controlSenior, 1010e18, "unrealized projection excluded from rate exposure");
        assertTrue(vm.revertToState(snapshot));
        if (!_conservative()) {
            uint256 amount = a.srtBaseNav();
            _deposit(0, amount);
            assertGt(BoughtProjectionTestLib.read(address(a)).net, 0);
            _exit(0, amount);
            assertApproxEqAbs(IYieldSourceState(address(a)).srtPaidProjected(), 0, 2);
        }
        _assertOriginalAllocation();
        vm.warp(block.timestamp + 12 hours);
        reportedRate = 1.02e18;
        _settleNow(2100e18);
        assertApproxEqAbs(a.srtBaseNav(), controlSenior, 2, "purchased projection does not earn extra rate gain");
        assertApproxEqAbs(a.jrtBaseNav(), controlJunior, 2, "no duplicate Junior debit");
    }

    function test_depositRateExposureIsWeightedByTime() public {
        vm.warp(block.timestamp + 12 hours);
        _deposit(0, 1000e18);
        vm.warp(block.timestamp + 12 hours);
        reportedRate = 1.02e18;
        _settleNow(3100e18);
        // Average settled Senior capital is 1,500; projected/purchased yield is excluded.
        assertEq(a.srtBaseNav(), 2015e18, "rate yield uses time-weighted capital");
        assertEq(a.jrtBaseNav(), 1085e18);
    }
}

abstract contract BenchmarkProjectionTests is ProjectionYieldSourceBase {
    function _benchmark() internal pure override returns (bool) { return true; }

    function test_finalIntervalBenchmarkOverridesLowerSourceGain() public {
        vm.warp(block.timestamp + 365 days);
        reportedRate = 1.005e18;
        _settleNow(2040e18);
        // Benchmark = 10% * 1,000. Source gain is 10 (NAV mode) or 2.5 (rate mode).
        assertApproxEqAbs(a.srtBaseNav(), 1100e18, 1000, "benchmark replaces rather than adds to source gain");
        assertApproxEqAbs(a.jrtBaseNav(), 940e18, 1000, "Junior funds benchmark shortfall");
        assertEq(a.insuranceAmount(), 0);
    }

    function test_higherSourceGainOverridesBenchmark() public {
        vm.warp(block.timestamp + 1 days);
        reportedRate = 1.02e18;
        _settleNow(2100e18);
        uint256 expectedGain = _rates() ? 10e18 : 25e18;
        assertEq(a.srtBaseNav(), 1000e18 + expectedGain, "not source gain plus benchmark");
        assertEq(a.jrtBaseNav(), 1100e18 - expectedGain);
    }

    function test_benchmarkProjectionUnwindsBeforeTrueUp() public {
        vm.warp(block.timestamp + 12 hours);
        if (_isMtm()) { live = 2001e18; }
        _checkpoint();
        assertGt(IYieldSourceState(address(a)).srtPnLBenchmark(), 0, "benchmark accrued");
        assertGt(a.srtPnLProjected(), 0, "benchmark funded as projection");
        _assertOriginalAllocation();
        uint256 benchmark = IYieldSourceState(address(a)).srtPnLBenchmark();
        int256 projection = a.srtPnLProjected();
        _checkpoint();
        assertEq(IYieldSourceState(address(a)).srtPnLBenchmark(), benchmark, "same interval not accrued twice");
        assertEq(a.srtPnLProjected(), projection, "same interval not projected twice");
        _settleNow(2001e18);
        uint256 sourceGain = _rates() ? 0 : 0.25e18;
        uint256 expectedGain = benchmark > sourceGain ? benchmark : sourceGain;
        assertApproxEqAbs(a.srtBaseNav(), 1000e18 + expectedGain, 2, "projection not added to realized entitlement");
        assertApproxEqAbs(a.jrtBaseNav(), 1001e18 - expectedGain, 2);
    }

    function test_zeroNewBenchmarkAfterJuniorDepletion() public {
        _reconcile(500e18);
        assertEq(a.jrtBaseNav(), 1e18, "Junior depleted");
        vm.warp(block.timestamp + 1 days);
        _checkpoint();
        assertEq(IYieldSourceState(address(a)).srtPnLBenchmark(), 0, "no new benchmark while depleted");
        assertEq(a.srtPnLProjected(), 0, "no new projected yield while depleted");
        _assertConservation("depleted benchmark");
    }
}

contract DYSRateProjectionTest is RateProjectionTests {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return true; }
}
contract DYSLiveRateProjectionTest is RateProjectionTests {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return false; }
}
contract MTMRateProjectionTest is RateProjectionTests {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure override returns (bool) { return true; }
}
contract MTMLiveRateProjectionTest is RateProjectionTests {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure override returns (bool) { return false; }
}
contract DYSBenchmarkProjectionTest is BenchmarkProjectionTests {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return true; }
    function _rates() internal pure override returns (bool) { return false; }
}
contract DYSLiveBenchmarkProjectionTest is BenchmarkProjectionTests {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return false; }
    function _rates() internal pure override returns (bool) { return false; }
}
contract MTMBenchmarkProjectionTest is BenchmarkProjectionTests {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure override returns (bool) { return true; }
    function _rates() internal pure override returns (bool) { return false; }
}
contract MTMLiveBenchmarkProjectionTest is BenchmarkProjectionTests {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure override returns (bool) { return false; }
    function _rates() internal pure override returns (bool) { return false; }
}
contract DYSRateBenchmarkProjectionTest is BenchmarkProjectionTests {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return true; }
    function _rates() internal pure override returns (bool) { return true; }
}
contract MTMRateBenchmarkProjectionTest is BenchmarkProjectionTests {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure override returns (bool) { return true; }
    function _rates() internal pure override returns (bool) { return true; }
}
