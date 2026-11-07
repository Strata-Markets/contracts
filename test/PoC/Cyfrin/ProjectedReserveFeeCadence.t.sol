// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { UD60x18 } from "@prb/math/src/ud60x18/ValueType.sol";

import { AccessControlManager } from "../../../contracts/governance/AccessControlManager.sol";
import { ISharesCooldown } from "../../../contracts/tranches/interfaces/cooldown/ISharesCooldown.sol";
import { StrataCDO } from "../../../contracts/tranches/StrataCDO.sol";
import { Tranche } from "../../../contracts/tranches/Tranche.sol";
import { DiscreteAccounting } from "../../../contracts/tranches/DiscreteAccounting.sol";
import { DYSAccounting } from "../../../contracts/tranches/DYSAccounting.sol";
import { MTMAccounting } from "../../../contracts/tranches/MTMAccounting.sol";
import { IRiskPremiumModel } from "../../../contracts/tranches/accounting/premium/IRiskPremiumModel.sol";
import { RiskPremiumPower } from "../../../contracts/tranches/accounting/premium/RiskPremiumPower.sol";
import { IAccounting } from "../../../contracts/tranches/interfaces/IAccounting.sol";
import { IStrategy } from "../../../contracts/tranches/interfaces/IStrategy.sol";
import { ITranche } from "../../../contracts/tranches/interfaces/ITranche.sol";
import { IStrataCDO } from "../../../contracts/tranches/interfaces/IStrataCDO.sol";
import { IAprPairFeed } from "../../../contracts/tranches/interfaces/IAprPairFeed.sol";
import { MockERC20 } from "../../../contracts/test/MockERC20.sol";
import { MockAprPairFeed } from "../../../contracts/test/MockAprPairFeed.sol";
import { MockMTMStrategy } from "../../../contracts/test/MockMTMStrategy.sol";

/// @dev Shared accounting ABI
interface IProjAccounting {
    function reserveNav() external view returns (uint256);
    function underwriterFeeNav() external view returns (uint256);
    function srtBaseNav() external view returns (uint256);
    function jrtBaseNav() external view returns (uint256);
    function jrtNavProjected() external view returns (uint256);
    function setReserveBps(uint256) external;
    function setUnderwriterFeeBps(uint256) external;
    function setRiskParameters(UD60x18, UD60x18, UD60x18) external;
    function setRiskModel(IRiskPremiumModel) external;
    function nav() external view returns (uint256);
    function feeWatermarkNav() external view returns (uint256);
}

/// @notice Adapted from Cyfrin f-115. The projected NAV estimate should substantially reduce
///         reserve-fee cadence differences without promising exact gross-gain tracking.
/// @dev Compare against a zero-reserve-fee control to isolate ordinary index compounding.
abstract contract ProjectedReserveFeeCadenceBase is Test {
    uint256 constant JRT_DEP = 2_000_000e18;
    uint256 constant SRT_DEP = 8_000_000e18;
    uint256 constant LOSS = 10_000e18;
    uint256 constant EPOCH = 7 days;
    uint256 constant STEPS = 168;
    uint256 constant RESERVE_BPS = 0.1e18;

    AccessControlManager acm;
    StrataCDO cdo;
    Tranche jrt;
    Tranche srt;
    IProjAccounting accounting;
    MockMTMStrategy strategy;
    MockERC20 token;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function _deployAccounting(IAprPairFeed feed) internal virtual returns (address);
    function _strategyEpoch() internal pure virtual returns (uint256);

    function _setRiskPremium(UD60x18 x, UD60x18 y, UD60x18 k) internal virtual {
        accounting.setRiskParameters(x, y, k);
    }

    bool conservative;

    function setUp() public {
        _deployMarket(false);
    }

    function _deployMarket(bool conservative_) internal {
        conservative = conservative_;
        vm.warp(1_790_000_000);
        token = new MockERC20("BASE", 18);
        acm = new AccessControlManager(address(this));
        cdo = StrataCDO(address(new ERC1967Proxy(
            address(new StrataCDO(token, ISharesCooldown(address(0)))),
            abi.encodeWithSelector(StrataCDO.initialize.selector, address(this), address(acm))
        )));
        jrt = _tranche("JRT");
        srt = _tranche("SRT");

        MockAprPairFeed feed = new MockAprPairFeed();
        feed.updateRoundData(50_000_000_000, 100_000_000_000, uint64(block.timestamp)); // 5% target, 10% base
        accounting = IProjAccounting(_deployAccounting(IAprPairFeed(address(feed))));

        strategy = MockMTMStrategy(address(new ERC1967Proxy(
            address(new MockMTMStrategy(IERC20(address(token)))),
            abi.encodeWithSelector(
                MockMTMStrategy.initialize.selector,
                address(this), address(acm), IStrataCDO(address(cdo)), address(0), address(0)
            )
        )));
        strategy.setEpochDuration(_strategyEpoch());

        acm.grantRole(keccak256("PAUSER_ROLE"), address(this));
        acm.grantRole(keccak256("UPDATER_STRAT_CONFIG_ROLE"), address(this));
        cdo.configure(IAccounting(address(accounting)), IStrategy(address(strategy)), ITranche(address(jrt)), ITranche(address(srt)));
        cdo.setActionStates(address(jrt), true, true);
        cdo.setActionStates(address(srt), true, true);
        // flat 50% risk premium, so the Senior APR is the 5% target throughout
        _setRiskPremium(UD60x18.wrap(0.5e18), UD60x18.wrap(0), UD60x18.wrap(1e18));
        accounting.setReserveBps(RESERVE_BPS);

        _deposit(jrt, alice, JRT_DEP);
        _deposit(srt, bob, SRT_DEP);

        // realized loss: reconciliation lowers NAV, the watermark stays
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        strategy.setTotalAssets(strategy.totalAssetsValue() - LOSS);
        _poke();
    }

    function _tranche(string memory name) internal returns (Tranche) {
        return Tranche(address(new ERC1967Proxy(
            address(new Tranche(conservative)),
            abi.encodeWithSelector(
                Tranche.initialize.selector,
                address(this), address(acm), name, name, IERC20(address(token)), IStrataCDO(address(cdo))
            )
        )));
    }

    function _deposit(Tranche t, address user, uint256 amount) internal {
        token.mint(user, amount);
        vm.startPrank(user);
        token.approve(address(t), amount);
        t.deposit(amount, user);
        vm.stopPrank();
    }

    /// @dev Checkpoint through the authorized tranche-to-CDO path used by user flows
    function _poke() internal {
        vm.prank(address(jrt));
        cdo.updateAccounting();
    }

    /// @dev Projects one epoch in `steps` equal refreshes and returns the Junior tranche's assets
    function _project(uint256 steps) internal returns (uint256) {
        for (uint256 i; i < steps; ++i) {
            vm.warp(vm.getBlockTimestamp() + EPOCH / steps);
            _poke();
        }
        return jrt.totalAssets();
    }

    /// @dev Junior assets after many refreshes minus after one refresh, from the current state
    function _cadenceGap() internal returns (int256 gap) {
        uint256 snap = vm.snapshotState();
        int256 juniorOne = int256(_project(1));
        vm.revertToState(snap);
        gap = int256(_project(STEPS)) - juniorOne;
        vm.revertToState(snap);
    }

    /// @dev Projects with `steps` refreshes, then the strategy reports `realizedGain` and the next refresh
    ///      reconciles; returns the Junior assets drop at reconciliation
    function _dropAtReconciliation(uint256 steps, uint256 realizedGain) internal returns (int256 drop) {
        uint256 snap = vm.snapshotState();
        _project(steps);
        vm.warp(vm.getBlockTimestamp() + 1);
        int256 projected = int256(jrt.totalAssets());
        strategy.setTotalAssets(strategy.totalAssetsValue() + realizedGain);
        _poke();
        drop = projected - int256(jrt.totalAssets());
        vm.revertToState(snap);
    }

    function _abs(int256 x) internal pure returns (uint256) {
        return x < 0 ? uint256(-x) : uint256(x);
    }

    /// @dev Base gain the one-refresh projection books over the epoch on the settled NAV
    function _epochGain() internal view returns (uint256) {
        return accounting.nav() * (0.1e18 * EPOCH / 365 days) / 1e18;
    }

    function _flow(uint256 kind) internal {
        if (kind == 1) {
            _deposit(jrt, alice, 500_000e18);
        } else if (kind == 2) {
            _deposit(srt, bob, 500_000e18);
        } else if (kind == 3) {
            uint256 shares = jrt.balanceOf(alice) / 2;
            vm.prank(alice);
            jrt.redeem(shares, alice, alice);
        } else if (kind == 4) {
            uint256 shares = srt.balanceOf(bob) / 2;
            vm.prank(bob);
            srt.redeem(shares, bob, bob);
        }
    }

    function _runPath(uint256 steps, uint256 kind) internal returns (uint256) {
        uint256 start = block.timestamp;
        for (uint256 i; i < steps; ++i) {
            vm.warp(start + (i + 1) * EPOCH / 2 / steps);
            _poke();
        }
        _flow(kind);
        for (uint256 i; i < steps; ++i) {
            vm.warp(start + EPOCH / 2 + (i + 1) * EPOCH / 2 / steps);
            _poke();
        }
        return jrt.totalAssets();
    }

    function _flowGap(uint256 kind) internal returns (int256 gap, uint256 juniorFrequent) {
        uint256 snap = vm.snapshotState();
        uint256 sparse = _runPath(1, kind);
        vm.revertToState(snap);
        uint256 frequent = _runPath(84, kind);
        vm.revertToState(snap);
        return (int256(frequent) - int256(sparse), frequent);
    }

    function _measure(uint256 kind, bool underwriter) internal {
        if (underwriter) {
            vm.prank(address(cdo));
            accounting.setUnderwriterFeeBps(0.2e18);
        }
        (int256 withFee, uint256 juniorWithFee) = _flowGap(kind);
        accounting.setReserveBps(0);
        (int256 withoutFee, uint256 juniorWithoutFee) = _flowGap(kind);
        // All these paths recover above the watermark: frequent updates must not omit the fee.
        assertGt(juniorWithoutFee - juniorWithFee, 100e18, "hourly projection includes reserve fees");
        // Expected underwriter fees and forfeitures reduce the inferred gross projection.
        uint256 tolerance = underwriter ? 4e18 : 0.1e18;
        assertLe(_abs(withFee - withoutFee), tolerance, "bounded fee-related cadence difference");
    }

    function test_AuditorScenario() public {
        assertEq(accounting.feeWatermarkNav() - accounting.nav(), LOSS);
        uint256 gain = _epochGain();
        int256 withFee = _cadenceGap();
        accounting.setReserveBps(0);
        int256 withoutFee = _cadenceGap();
        accounting.setReserveBps(RESERVE_BPS);
        assertLe(_abs(withFee - withoutFee), 1e12, "original projected-fee gap removed");
        // Reconciliation may still differ through ordinary compounding and Senior allocation.
        assertLt(_abs(_dropAtReconciliation(1, gain)), 30e18);
        assertLt(_abs(_dropAtReconciliation(STEPS, gain)), 30e18);
    }

    function test_JuniorDeposit() public { _measure(1, false); }
    function test_SeniorDeposit() public { _measure(2, false); }
    function test_JuniorExit() public { _measure(3, false); }
    function test_SeniorExit() public { _measure(4, false); }
    function test_UnderwriterFee() public { _measure(0, true); }

    /// @dev Measure the fee-only effect against the same flow with reserve fees disabled.
    ///      Two checkpoints per epoch (one per half), 12-hour and hourly cadences share flow times.
    function test_feeCadenceMeasurements() public {
        for (uint256 kind; kind < 6; ++kind) {
            uint256 root = vm.snapshotState();
            if (kind == 5) {
                vm.prank(address(cdo));
                accounting.setUnderwriterFeeBps(0.2e18);
            }
            uint256 flow = kind == 5 ? 0 : kind;
            uint256 baseline = vm.snapshotState();
            uint256 sparse = _runPath(1, flow);
            vm.revertToState(baseline);
            accounting.setReserveBps(0);
            uint256 sparseControl = _runPath(1, flow);
            for (uint256 cadence; cadence < 2; ++cadence) {
                // Seven checkpoints per half gives a 12-hour cadence; 84 gives hourly.
                uint256 steps = cadence == 0 ? 7 : 84;
                vm.revertToState(baseline);
                uint256 frequent = _runPath(steps, flow);
                vm.revertToState(baseline);
                accounting.setReserveBps(0);
                uint256 control = _runPath(steps, flow);
                uint256 difference = _abs(
                    (int256(frequent) - int256(sparse))
                    - (int256(control) - int256(sparseControl))
                );
                emit log_named_uint("flow (5 = underwriter fees)", kind);
                emit log_named_uint("checkpoints per half epoch", steps);
                emit log_named_uint("fee-only cadence difference (wei)", difference);
                // Scenario-specific regression ceilings, rounded up from measured maxima:
                // no flow/deposits < 1.26e8 wei; exits < 0.000043568 assets;
                // 20% UW fee < 0.007094 (12-hour) / 3.205954 (hourly) assets.
                // These are approximation budgets for this 10M/7-day fixture, not universal bounds.
                uint256 limit = kind == 5
                    ? (cadence == 0 ? 0.0071e18 : 3.206e18)
                    : (kind >= 3 ? 0.000044e18 : 126_000_000);
                assertLe(difference, limit, "fee-only cadence regression budget");
            }
            vm.revertToState(root);
        }
    }

}

abstract contract ConservativeProjectedReserveFeeCadenceBase is ProjectedReserveFeeCadenceBase {
    function test_realizedPerformanceFeeIsIndependentOfProjectionCadence() public {
        vm.prank(address(cdo));
        accounting.setUnderwriterFeeBps(0.2e18);
        uint256 root = vm.snapshotState();
        uint256[3] memory cadences = [uint256(1), 14, 168];
        for (uint256 i; i < cadences.length; ++i) {
            _project(cadences[i]);
            assertEq(accounting.reserveNav(), 0);
            assertEq(accounting.underwriterFeeNav(), 0);
            vm.warp(block.timestamp + 1);
            strategy.setTotalAssets(strategy.totalAssetsValue() + 20_000e18);
            _poke();
            assertEq(accounting.reserveNav(), 1000e18,
                "20k realized gain less 10k watermark gap, charged at 10%");
            vm.revertToState(root);
        }
    }

    function test_projectionEstimatesDoNotBookFeeBuckets() public {
        uint256 seniorBefore = accounting.srtBaseNav();
        uint256 snap = vm.snapshotState();
        _project(1);
        uint256 gross = accounting.srtBaseNav() - seniorBefore;
        uint256 juniorWithoutFee = accounting.jrtBaseNav();
        uint256 projectedJunior = accounting.jrtNavProjected();
        vm.revertToState(snap);
        vm.prank(address(cdo));
        accounting.setUnderwriterFeeBps(0.2e18);
        _project(1);
        uint256 estimate = gross * 0.1e18 / 1e18; // 50% risk premium * 20% UW fee.
        assertEq(accounting.srtBaseNav(), seniorBefore + gross - estimate);
        assertEq(accounting.jrtBaseNav(), juniorWithoutFee + estimate,
            "real Junior funds only net Senior projection");
        assertEq(accounting.jrtNavProjected(), projectedJunior,
            "redeemable Junior still excludes expected UW fee");
        assertEq(accounting.reserveNav(), 0, "projection does not book performance fees");
        assertEq(accounting.underwriterFeeNav(), 0, "projection does not book UW fees");

        uint256 gain = 20_000e18;
        vm.warp(block.timestamp + 1);
        strategy.setTotalAssets(strategy.totalAssetsValue() + gain);
        _poke();
        assertEq(accounting.reserveNav(), (gain - LOSS) / 10,
            "actual performance fee uses realized gain above watermark");
        assertGt(accounting.underwriterFeeNav(), 0, "UW fee booked at reconciliation");
        uint256 reserve = accounting.reserveNav();
        uint256 underwriter = accounting.underwriterFeeNav();
        _poke();
        assertEq(accounting.reserveNav(), reserve);
        assertEq(accounting.underwriterFeeNav(), underwriter);
    }

    /// @dev DYS and MTM take their risk premium from an external model only
    function _setRiskPremium(UD60x18 x, UD60x18 y, UD60x18 k) internal override {
        accounting.setRiskModel(new RiskPremiumPower(x, y, k));
    }

    function test_ConservativeJuniorExit() public { _deployMarket(true); _measure(3, false); }
    function test_ConservativeSeniorExit() public { _deployMarket(true); _measure(4, false); }
}

contract ProjectedReserveFeeCadenceDiscreteTest is ProjectedReserveFeeCadenceBase {
    /// @dev `totalAssets(nav, navTimestamp)` reads the live value while the anchor is within the window
    function _strategyEpoch() internal pure override returns (uint256) { return 30 days; }

    function _deployAccounting(IAprPairFeed feed) internal override returns (address) {
        return address(new ERC1967Proxy(address(new DiscreteAccounting(18, false)), abi.encodeWithSelector(
            DiscreteAccounting.initialize.selector, address(this), address(acm), IStrataCDO(address(cdo)), feed
        )));
    }
}

contract ProjectedReserveFeeCadenceDYSTest is ConservativeProjectedReserveFeeCadenceBase {
    function _strategyEpoch() internal pure override returns (uint256) { return 30 days; }

    function _deployAccounting(IAprPairFeed feed) internal override returns (address) {
        return address(new ERC1967Proxy(address(new DYSAccounting(18, false, false, false, false, conservative)), abi.encodeWithSelector(
            DYSAccounting.initialize.selector, address(this), address(acm), IStrataCDO(address(cdo)), feed
        )));
    }
}

contract ProjectedReserveFeeCadenceMTMTest is ConservativeProjectedReserveFeeCadenceBase {
    /// @dev `totalAssetsSnapshot(nav, navTimestamp)` reads the live value in any later block
    function _strategyEpoch() internal pure override returns (uint256) { return 0; }

    function _deployAccounting(IAprPairFeed feed) internal override returns (address) {
        return address(new ERC1967Proxy(address(new MTMAccounting(18, false, false, false, false, conservative, false)), abi.encodeWithSelector(
            MTMAccounting.initialize.selector, address(this), address(acm), IStrataCDO(address(cdo)), feed
        )));
    }
}
