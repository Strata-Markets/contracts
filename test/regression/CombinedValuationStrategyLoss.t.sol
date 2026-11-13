// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {IAprPairFeed} from "../../contracts/tranches/interfaces/IAprPairFeed.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice VAL-02: pledged Junior backing cannot absorb a realized loss without replenishing coverage.
/// @dev Real accounting with synchronous capacity-limited mock insurance; no fees, APR, or user flows.
///      MTM marks are settled here. Unsettled MTM loss timing is a separate accepted policy.
abstract contract CombinedValuationStrategyLossBase is StoredNavFixture {
    function _conservative() internal pure virtual returns (bool);
    function latestRoundData() external view override returns (IAprPairFeed.TRound memory) {
        return IAprPairFeed.TRound(0, 0, uint64(block.timestamp), 1);
    }

    function _observeLoss(uint256 loss) internal {
        vm.warp(block.timestamp + 1);
        live = 2000e18 - loss;
        settled = live;
        observed = block.timestamp;
    }

    function _run(uint128 price, uint256 loss, uint256 capacity, uint256 order) internal {
        pool.setCapacity(capacity);
        uint256 requiredSenior = uint256(1000e18) * 1e18 / price;
        // Independent balance-sheet expectation: preserve Junior dust and Senior's $1,000 position.
        uint256 needed = requiredSenior + 1e18 - (2000e18 - loss);
        uint256 expectedClaim = Math.min(needed, capacity);
        if (order == 0) {
            _price(price);
            uint256 claimBefore = a.insuranceAmount();
            uint256 capacityBefore = pool.capacity();
            if (price == 0.8e18) {
                assertEq(claimBefore, 0);
                (uint256 juniorBefore, uint256 seniorBefore,) = a.totalAssets();
                assertEq(juniorBefore, 750e18, "250 Junior assets already pledged");
                assertEq(seniorBefore, 1250e18);
            }
            _observeLoss(loss);
            _checkpoint();
            assertEq(a.insuranceAmount() - claimBefore, expectedClaim - claimBefore, "loss tops up existing protection");
            assertEq(capacityBefore - pool.capacity(), expectedClaim - claimBefore, "new claim is actually covered");
        } else if (order == 1) {
            _observeLoss(loss);
            _checkpoint();
            _price(price);
        } else {
            _observeLoss(loss);
            assertEq(a.nav(), 2000e18, "loss has not yet been checkpointed");
            // The setter checkpoints pending strategy PnL and applies the new valuation in one call.
            _price(price);
        }
        assertEq(a.nav(), 2000e18 - loss);
        assertEq(a.insuranceAmount(), expectedClaim, "both losses covered without double counting backing");
        assertEq(capacity - pool.capacity(), expectedClaim, "no redundant slash across event orders");
        (uint256 junior, uint256 senior,) = a.totalAssets();
        assertEq(junior, 1e18, "protected Junior dust");
        assertEq(senior, requiredSenior - (needed - expectedClaim), "uncovered portion is explicit Senior loss");
        _assertConservation("combined loss final state");
        uint256 credit = DYSAccounting(address(a)).srtInsuranceFundNav();
        uint256 realizedClaim = Math.saturatingSub(loss, 999e18);
        assertEq(credit, expectedClaim - realizedClaim, "valuation credit excludes realized-loss claim");
        assertEq(a.srtBaseNav(), 1000e18 + credit, "realized insurance restores principal; valuation adds credit");
        assertEq(a.jrtBaseNav(), Math.max(Math.saturatingSub(1000e18, loss), 1e18));
        uint256 s = a.srtBaseNav();
        uint256 j = a.jrtBaseNav();
        uint256 remaining = pool.capacity();
        for (uint256 i; i < 3; ++i) {
            _checkpoint();
            assertEq(a.insuranceAmount(), expectedClaim);
            assertEq(pool.capacity(), remaining, "identical checkpoint must not slash again");
            assertEq(DYSAccounting(address(a)).srtInsuranceFundNav(), credit);
            assertEq(a.srtBaseNav(), s);
            assertEq(a.jrtBaseNav(), j);
        }
    }

    function _allOrders(uint128 price, uint256 loss, uint256 capacity) internal {
        for (uint256 order; order < 3; ++order) {
            uint256 snapshot = vm.snapshotState();
            _run(price, loss, capacity, order);
            assertTrue(vm.revertToState(snapshot));
        }
    }

    function test_pledgedJuniorLossRequiresAdditionalCoverageAllOrders() public {
        // At $0.80, Junior's 1,000 includes 250 pledged tokens. Losing 800 needs 51 coverage,
        // despite the loss fitting inside factual Junior NAV before applying the valuation.
        _allOrders(0.8e18, 800e18, 10_000e18);
    }
    function test_realizedAndValuationClaimsCoexistAllOrders() public {
        // 1,200 strategy loss: 201 realized-loss claim plus 250 valuation credit = 451.
        _allOrders(0.8e18, 1200e18, 10_000e18);
    }
    function test_existingValuationClaimIsToppedUpAllOrders() public {
        // $0.40 requires 501 initially; the later 200 loss requires another 200.
        _allOrders(0.4e18, 200e18, 10_000e18);
    }
    function test_capacityShortfallRemainsVisibleAllOrders() public {
        _allOrders(0.8e18, 800e18, 50e18);
        _allOrders(0.4e18, 200e18, 600e18);
    }
    function testFuzz_lossAcrossJuniorDepletion(uint256 loss, uint8 order) public {
        loss = bound(loss, 750e18, 1200e18);
        _run(0.8e18, loss, 10_000e18, uint256(order) % 3);
    }
}

contract DYSLiveCombinedLossTest is CombinedValuationStrategyLossBase {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure virtual override returns (bool) { return false; }
    function _implementation() internal override returns (address) {
        return address(new DYSAccounting(18, false, false, false, true, _conservative()));
    }
}
contract DYSConservativeCombinedLossTest is DYSLiveCombinedLossTest {
    function _conservative() internal pure override returns (bool) { return true; }
}
contract MTMLiveCombinedLossTest is CombinedValuationStrategyLossBase {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure virtual override returns (bool) { return false; }
    function _implementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, _conservative(), true));
    }
}
contract MTMConservativeCombinedLossTest is MTMLiveCombinedLossTest {
    function _conservative() internal pure override returns (bool) { return true; }
}
