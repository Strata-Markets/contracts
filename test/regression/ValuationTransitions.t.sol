// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice VAL-01: entry basis is stored in USD, not in depegged base-token units.
/// @dev Accounting hooks isolate tracker arithmetic; the pooled policy suite exercises real Tranche exits.
abstract contract ValuationTransitionsBase is StoredNavFixture {
    function _conservative() internal pure virtual returns (bool);
    function _gross() internal view returns (uint256) { return DYSAccounting(address(a)).srtFundedGrossNav(); }
    function _basis() internal view returns (uint256) { return DYSAccounting(address(a)).srtFundNav(); }
    function _assertTrackers(uint256 gross, uint256 basis) internal view {
        assertEq(_gross(), gross, "remaining gross entry NAV");
        assertEq(_basis(), basis, "remaining USD entry cost basis");
        _assertConservation("self-fund lifecycle");
    }
    function _assertEffective() internal view {
        assertEq(a.insuranceAmount(), 0, "this branch isolates Junior backing");
        uint256 price = a.valuationPrice();
        uint256 cap = Math.min(_basis() * 1e18 / price, _gross() * (1e18 - price) / price);
        uint256 topUp = Math.saturatingSub(a.srtBaseNav() * 1e18 / price - a.srtBaseNav(), cap);
        (uint256 junior, uint256 senior,) = a.totalAssets();
        assertEq(senior, a.srtBaseNav() + topUp, "current-price cap applied only when reading");
        assertEq(junior, a.jrtBaseNav() - topUp);
    }

    function test_multipleEntryPricesPartialExitAndRecovery() public {
        _deposit(0, 100e18); // Entry at par never creates self-funding.
        _assertTrackers(0, 0);
        _price(0.8e18);
        _deposit(0, 400e18);
        _assertTrackers(400e18, 80e18);
        _assertEffective();
        _price(0.95e18);
        _assertTrackers(400e18, 80e18);
        _assertEffective();
        _deposit(0, 190e18);
        _assertTrackers(590e18, 89.5e18);
        (, uint256 senior,) = a.totalAssets();
        uint256 gross = 590e18 - Math.mulDiv(590e18, 123e18, senior);
        uint256 basis = 89.5e18 - Math.mulDiv(89.5e18, 123e18, senior);
        _exit(0, 123e18);
        _assertTrackers(gross, basis);
        _price(0.8e18);
        _assertTrackers(gross, basis);
        _assertEffective();
        _deposit(0, 80e18);
        _assertTrackers(gross + 80e18, basis + 16e18);
        _price(1e18);
        _assertTrackers(0, 0);
        _price(0.8e18); // A new depeg must not resurrect the previous episode's basis.
        _assertTrackers(0, 0);
    }

    function test_priceRoundTripAloneDoesNotEraseEntryBasis() public {
        _price(0.8e18);
        _deposit(0, 400e18);
        (uint256 junior, uint256 senior,) = a.totalAssets();
        for (uint256 i; i < 3; ++i) {
            _price(0.95e18);
            _assertTrackers(400e18, 80e18);
            _assertEffective();
            _price(0.8e18);
            (uint256 j, uint256 s,) = a.totalAssets();
            assertEq(j, junior);
            assertEq(s, senior);
            _assertTrackers(400e18, 80e18);
        }
        _price(1e18);
        _assertTrackers(0, 0);
    }

    function test_retainedFeesAndExplicitReserveFeeScaleOnlyConsumedBacking() public {
        _price(0.8e18);
        _deposit(0, 400e18);
        uint256 reserve = a.reserveNav();
        a.accrueFee(false, 10e18); // Valuation entry automatically enables full retention.
        a.accrueFee(true, 10e18);
        assertEq(a.reserveNav(), reserve);
        _assertTrackers(400e18, 80e18);
        a.setFeeRetentionBps(0.5e18, 0.5e18); // Explicit operator restoration.
        (, uint256 senior,) = a.totalAssets();
        a.accrueFee(false, 10e18);
        uint256 gross = 400e18 - Math.mulDiv(400e18, 5e18, senior);
        uint256 basis = 80e18 - Math.mulDiv(80e18, 5e18, senior);
        _assertTrackers(gross, basis);
        assertEq(a.reserveNav(), reserve + 5e18);
        a.accrueFee(true, 10e18);
        _assertTrackers(gross, basis);
        assertEq(a.reserveNav(), reserve + 10e18);
        _price(0.95e18);
        _price(0.8e18);
        _assertTrackers(gross, basis);
        _price(1e18);
        _assertTrackers(0, 0);
    }

    function test_realizedSeniorLossScalesBothTrackersBeforeRecovery() public {
        _price(0.8e18);
        _deposit(0, 400e18);
        pool.setCapacity(0);
        uint256 seniorBefore = a.srtBaseNav();
        _reconcile(1000e18);
        assertLt(a.srtBaseNav(), seniorBefore, "loss reaches Senior");
        assertEq(a.insuranceAmount(), 0);
        uint256 gross = Math.mulDiv(400e18, a.srtBaseNav(), seniorBefore);
        uint256 basis = Math.mulDiv(80e18, a.srtBaseNav(), seniorBefore);
        _assertTrackers(gross, basis);
        _price(0.95e18);
        _price(0.8e18);
        _assertTrackers(gross, basis);
        _price(1e18);
        _assertTrackers(0, 0);
    }

    function test_projectionUnwindDoesNotWriteDownEntryBasis() public {
        _price(0.8e18);
        _deposit(0, 400e18);
        vm.warp(block.timestamp + 12 hours);
        if (_isMtm()) { live += 40e18; }
        _checkpoint();
        assertGt(a.srtPnLProjected(), 0);
        _assertTrackers(400e18, 80e18);
        _price(0.95e18);
        _price(0.8e18);
        _assertTrackers(400e18, 80e18);
        // Genuine reconciliation, economically flat to within one wei.
        _reconcile(settled + 1);
        assertEq(a.srtPnLProjected(), 0);
        _assertTrackers(400e18, 80e18);
        _price(1e18);
        _assertTrackers(0, 0);
    }

    function test_projectedEntryPartialExitThenRealizedLossAndRepeg() public {
        _price(0.8e18);
        _deposit(0, 400e18);
        vm.warp(block.timestamp + 12 hours);
        if (_isMtm()) { live += 40e18; }
        _checkpoint();
        assertGt(a.srtPnLProjected(), 0);
        _price(0.95e18);
        _deposit(0, 190e18);
        _assertTrackers(590e18, 89.5e18);
        (, uint256 seniorLive,, uint256 seniorSettled) = DYSAccounting(address(a)).totalAssetsLiveAndSettled();
        uint256 exitNav = _conservative() ? Math.min(seniorLive, seniorSettled) : seniorLive;
        uint256 gross = 590e18 - Math.mulDiv(590e18, 100e18, exitNav);
        uint256 basis = 89.5e18 - Math.mulDiv(89.5e18, 100e18, exitNav);
        _exit(0, 100e18);
        _assertTrackers(gross, basis);
        a.accrueFee(false, 2e18); // Full retention remains enabled during valuation loss.
        _assertTrackers(gross, basis);
        _price(0.8e18);
        _assertTrackers(gross, basis);
        pool.setCapacity(0);
        // First unwind the projection with a positive settled gain, preserving entry basis.
        _reconcile(settled + 40e18);
        _assertTrackers(gross, basis);
        uint256 principal = a.srtBaseNav();
        _reconcile(1000e18);
        assertLt(a.srtBaseNav(), principal);
        _assertTrackers(Math.mulDiv(gross, a.srtBaseNav(), principal), Math.mulDiv(basis, a.srtBaseNav(), principal));
        _price(1e18);
        _assertTrackers(0, 0);
    }
}

contract DYSLiveValuationTransitionsTest is ValuationTransitionsBase {
    function _isMtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure virtual override returns (bool) { return false; }
    function _implementation() internal override returns (address) {
        return address(new DYSAccounting(18, false, false, false, true, _conservative()));
    }
}
contract DYSConservativeValuationTransitionsTest is DYSLiveValuationTransitionsTest {
    function _conservative() internal pure override returns (bool) { return true; }
}
contract MTMLiveValuationTransitionsTest is ValuationTransitionsBase {
    function _isMtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure virtual override returns (bool) { return false; }
    function _implementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, _conservative(), true));
    }
}
contract MTMConservativeValuationTransitionsTest is MTMLiveValuationTransitionsTest {
    function _conservative() internal pure override returns (bool) { return true; }
}
