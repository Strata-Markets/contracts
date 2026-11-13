// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;
import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";

/// @notice Reproduces a stateful checkpoint failure with a single live loss and pending benchmark.
contract MTMDepletedBenchmarkCheckpointTest is StoredNavFixture {
    function _implementation() internal virtual override returns (address) {
        return address(new MTMAccounting(18, true, true, false, true, true, true));
    }
    function _isMtm() internal pure override returns (bool) { return true; }
    function test_pendingBenchmarkAtLiveDepletionMustNotDisappearOnRepeat() public {
        _checkPendingBenchmark(1);
    }

    function testFuzz_pendingBenchmarkSurvivesLiveDepletion(uint32 elapsed) public {
        _checkPendingBenchmark(bound(elapsed, 1, 365 days));
    }

    function _checkPendingBenchmark(uint256 elapsed) internal {
        a.setUnderwriterFeeBps(0.2e18);
        vm.warp(block.timestamp + elapsed);
        live = 500e18;
        _checkpoint();
        uint256 senior = a.srtBaseNav();
        uint256 junior = a.jrtBaseNav();
        uint256 benchmark = MTMAccounting(address(a)).srtPnLBenchmark();
        assertGt(benchmark, 0, "persist entitlement included in the live split");
        assertGt(senior, 1000e18, "Senior receives benchmark net of estimated fees");
        for (uint256 i; i < 3; ++i) {
            _checkpoint();
            assertEq(a.srtBaseNav(), senior, "identical checkpoint preserves pending benchmark allocation");
            assertEq(a.jrtBaseNav(), junior);
            assertEq(MTMAccounting(address(a)).srtPnLBenchmark(), benchmark);
            assertEq(a.insuranceAmount(), 0, "live projection does not allocate a real claim");
        }
        vm.warp(block.timestamp + 1 days);
        _checkpoint();
        assertEq(MTMAccounting(address(a)).srtPnLBenchmark(), benchmark, "depleted live Junior stops new accrual");
        assertEq(a.srtBaseNav(), senior);
        assertEq(a.jrtBaseNav(), junior);
    }
}

contract MTMLiveDepletedBenchmarkCheckpointTest is MTMDepletedBenchmarkCheckpointTest {
    function _implementation() internal override returns (address) {
        return address(new MTMAccounting(18, true, true, false, true, false, true));
    }
}

/// @notice Valuation headroom rounding can leave one wei allocatable on the next checkpoint.
contract MTMValuationCapCheckpointTest is StoredNavFixture {
    function _implementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, false, true));
    }
    function _isMtm() internal pure override returns (bool) { return true; }
    function test_roundedValuationCapStabilizesAfterOneWeiAdjustment() public {
        _deposit(0, 8);
        _price(0.6e18);
        vm.warp(block.timestamp + 1);
        live += 2000e18;
        _checkpoint();
        uint256 senior = a.srtBaseNav();
        uint256 junior = a.jrtBaseNav();
        uint256 claim = a.insuranceAmount();
        assertEq(claim, 0);
        _checkpoint();
        // Accept at most one wei of remaining headroom, transferred from Junior to Senior.
        assertGe(a.srtBaseNav(), senior);
        assertLe(a.srtBaseNav() - senior, 1, "rounding adjustment is at most one wei");
        assertEq(a.jrtBaseNav() + a.srtBaseNav(), junior + senior, "rounding only transfers NAV between tranches");
        assertEq(a.insuranceAmount(), claim, "rounding does not allocate coverage");

        senior = a.srtBaseNav();
        junior = a.jrtBaseNav();
        for (uint256 i; i < 10; ++i) {
            _checkpoint(); // Also verifies exact stored NAV conservation.
            assertEq(a.srtBaseNav(), senior, "further checkpoints do not accumulate rounding gains");
            assertEq(a.jrtBaseNav(), junior, "further checkpoints do not accumulate rounding losses");
            assertEq(a.insuranceAmount(), claim, "coverage remains unchanged");
        }
    }
}
