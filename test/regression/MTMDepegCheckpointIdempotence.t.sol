// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {StoredNavFixture} from "./StoredNavConservation.t.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";

/// @notice Deterministic reproduction extracted from STATE-01; no fuzz handler is involved.
/// @dev Live pricing, benchmark disabled, MTM projection enabled and a 1% daily loss floor.
///      Uninsured depeg entry preserves the floor; identical checkpoints must not reprice projected losses.
contract MTMDepegCheckpointIdempotenceTest is StoredNavFixture {
    function _implementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, false, true));
    }

    function _isMtm() internal pure override returns (bool) { return true; }

    function test_depegEntryWithExistingNegativeProjection() public {
        a.setFloorRate(0.01e18);
        vm.warp(block.timestamp + 1);
        live -= 90e18;
        _checkpoint();
        assertLt(a.srtPnLProjected(), 0, "start with an active projected loss");
        _price(0.4e18);
        assertEq(MTMAccounting(address(a)).floorRate(), 0);
        _checkpoint();
        uint256 claim = a.insuranceAmount();
        uint256 senior = a.srtBaseNav();
        uint256 junior = a.jrtBaseNav();
        int256 projection = a.srtPnLProjected();
        _checkpoint();
        assertEq(a.insuranceAmount(), claim);
        assertEq(a.srtBaseNav(), senior);
        assertEq(a.jrtBaseNav(), junior);
        assertEq(a.srtPnLProjected(), projection);
    }

    function test_unchangedDepegLossCheckpointMustNotRepriceCoverage() public {
        _checkDepegLoss(0.4e18);
    }

    function test_uninsuredDepegPreservesFloorAndCheckpointIsStable() public {
        _checkDepegLoss(0.6e18);
    }

    function _checkDepegLoss(uint128 price) internal {
        // The shared fixture starts with Junior = 1,000, Senior = 1,000 and strategy NAV = 2,000.
        a.setFloorRate(0.01e18);
        a.setUnderwriterFeeBps(0.2e18);
        a.setReserveBps(0.1e18);
        _price(price);
        assertEq(MTMAccounting(address(a)).floorRate(), a.insuranceAmount() > 0 ? 0 : 0.01e18, "only insured depeg disables floor");

        // A newer live observation loses 90 assets; settled NAV and its timestamp stay unchanged.
        vm.warp(block.timestamp + 1);
        live -= 90e18;
        assertEq(settled, 2000e18);
        _checkpoint();
        uint256 senior = a.srtBaseNav();
        uint256 junior = a.jrtBaseNav();
        uint256 claim = a.insuranceAmount();
        int256 projection = a.srtPnLProjected();
        emit log_named_uint("first Senior", senior);
        emit log_named_uint("first Junior", junior);
        emit log_named_uint("first claim", claim);
        emit log_named_int("first projection", projection);

        // No time, price, strategy mark or user flow changes between these checkpoints.
        _checkpoint();
        emit log_named_uint("second Senior", a.srtBaseNav());
        emit log_named_uint("second Junior", a.jrtBaseNav());
        emit log_named_uint("second claim", a.insuranceAmount());
        emit log_named_int("second projection", a.srtPnLProjected());
        assertEq(a.insuranceAmount(), claim, "identical checkpoint must not increase coverage");
        assertEq(a.srtBaseNav(), senior, "identical checkpoint must preserve Senior NAV");
        assertEq(a.jrtBaseNav(), junior, "identical checkpoint must preserve Junior NAV");
        assertEq(a.srtPnLProjected(), projection, "identical checkpoint must preserve projection");
    }
}
