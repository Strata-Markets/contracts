// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {UnlockedCoverageBase} from "../PoC/Cyfrin/UnlockedCoverage.t.sol";
import {Accounting} from "../../contracts/tranches/Accounting.sol";
import {DiscreteAccounting} from "../../contracts/tranches/DiscreteAccounting.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {MockERC20} from "../../contracts/test/MockERC20.sol";
import {MockMTMStrategy} from "../../contracts/test/MockMTMStrategy.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IStrataCDO} from "../../contracts/tranches/interfaces/IStrataCDO.sol";
import {IStrategy} from "../../contracts/tranches/interfaces/IStrategy.sol";
import {IAprPairFeed} from "../../contracts/tranches/interfaces/IAprPairFeed.sol";
import {ISharesCooldown} from "../../contracts/tranches/interfaces/cooldown/ISharesCooldown.sol";

/// @notice Queries each maximum and executes it from the same state, without a manual checkpoint.
/// @dev Real Tranche/CDO/accounting/cooldown, mocked strategy. Constant fees isolate coverage-floor limits.
contract MaxQuoteExecutionTest is UnlockedCoverageBase {
    enum Kind { Continuous, Discrete, DYS, MTM }
    uint256 unit;

    function _setup(Kind kind, uint8 decimals) internal {
        vm.warp(1_750_000_000);
        unit = 10 ** decimals;
        token = new MockERC20("BASE", decimals);
        _deployCore(IERC20Metadata(address(token)), decimals, AccFlags(false, true));
        feed.updateRoundData(0, 0, uint64(block.timestamp));
        address implementation;
        if (kind == Kind.Continuous) implementation = address(new Accounting(decimals));
        if (kind == Kind.Discrete) implementation = address(new DiscreteAccounting(decimals, true));
        if (kind == Kind.DYS) implementation = address(new DYSAccounting(decimals, false, true, false, false, true));
        if (implementation != address(0)) {
            // Common initialize/setter ABI; retain the shared fixture's typed reference.
            accounting = MTMAccounting(address(new ERC1967Proxy(implementation, abi.encodeWithSelector(
                MTMAccounting.initialize.selector, address(this), address(acm), IStrataCDO(address(cdo)), IAprPairFeed(address(feed))
            ))));
        }
        mtmStrategy = MockMTMStrategy(address(new ERC1967Proxy(address(new MockMTMStrategy(IERC20(address(token)))),
            abi.encodeWithSelector(MockMTMStrategy.initialize.selector, address(this), address(acm), IStrataCDO(address(cdo)), address(0), address(0)))));
        mtmStrategy.setEpochDuration(1 days);
        _finishCore(IStrategy(address(mtmStrategy)));
        acm.grantRole(keccak256("COOLDOWN_WORKER_ROLE"), address(cdo));
        cooldown.setTwoStepConfigManager(address(this));
        _deposit(jrt, alice, 230 * unit);
        _deposit(jrt, bob, 20 * unit); // Keep unrelated supply when Alice exits her full balance.
        _deposit(srt, bob, 1_000 * unit);
        accounting.setMinimumJrtSrtRatioBuffer(1e18);
        accounting.setFeeRetentionBps(0.5e18, 0.5e18);
        _setTerms(0, true);
    }

    function _setTerms(uint24 feePpm, bool lock) internal {
        uint32 duration = lock ? uint32(7 days) : 0;
        cooldown.setVaultExitBounds(address(jrt), ISharesCooldown.TExitUpperBounds({
            p0: 200_000, p1: 300_000,
            r0: ISharesCooldown.TExitParams(feePpm, duration),
            r1: ISharesCooldown.TExitParams(feePpm, duration),
            r2: ISharesCooldown.TExitParams(feePpm, duration)
        }));
    }

    function _assertQuotesExecute() internal {
        uint256 assets = jrt.maxWithdraw(alice);
        uint256 routedAssets = jrt.maxWithdraw(address(token), alice);
        uint256 shares = jrt.maxRedeem(alice);
        emit log_named_uint("maxWithdraw", assets);
        emit log_named_uint("maxRedeem", shares);
        assertEq(routedAssets, assets, "identity route has no extra restriction");
        uint256 previewShares = jrt.previewWithdraw(assets);
        uint256 previewAssets = jrt.previewRedeem(shares);
        assertLe(previewShares, jrt.balanceOf(alice));
        assertLe(shares, jrt.balanceOf(alice));
        if (assets == 0 && shares == 0) {
            // Zero means no exit is available; execution is allowed to reject zero-amount requests.
            assertEq(previewShares, 0);
            assertEq(previewAssets, 0);
            return;
        }
        uint256 snapshot = vm.snapshotState();
        vm.prank(alice);
        assertEq(jrt.withdraw(assets, alice, alice), previewShares, "withdraw matches preview");
        assertTrue(vm.revertToState(snapshot));
        vm.prank(alice);
        assertEq(jrt.withdraw(address(token), routedAssets, alice, alice), previewShares, "route withdrawal matches preview");
        assertTrue(vm.revertToState(snapshot));
        vm.prank(alice);
        assertEq(jrt.redeem(shares, alice, alice), previewAssets, "redeem matches preview");
        assertTrue(vm.revertToState(snapshot));
    }

    function _floors() internal {
        uint256[6] memory ratios = [uint256(0), 0.001e18, 0.025e18, 0.05e18, 0.1e18, 0.2e18];
        for (uint256 i; i < ratios.length; ++i) {
            emit log_named_uint("floor", ratios[i]);
            accounting.setMinimumJrtSrtRatio(ratios[i]);
            _assertQuotesExecute();
        }
    }

    function _matrix(Kind kind, uint8 decimals) internal {
        _setup(kind, decimals);
        emit log("no pending locks");
        _floors();
        accounting.setMinimumJrtSrtRatio(0.05e18);
        vm.prank(alice);
        jrt.redeem(100 ether, alice, alice);
        emit log("pending locks, zero fee");
        _floors();
        _setTerms(1_500, true);
        emit log("pending locks, 15 bps fee");
        _floors();
        accounting.setMinimumJrtSrtRatio(0);
        _setTerms(0, false);
        emit log("no floor and immediate exit");
        _assertQuotesExecute();
    }

    function _navChanges(Kind kind, uint8 decimals) internal {
        _setup(kind, decimals);
        vm.prank(alice);
        jrt.redeem(100 ether, alice, alice);
        uint256 snapshot = vm.snapshotState();
        vm.warp(block.timestamp + 2 days);
        token.mint(address(mtmStrategy), 125 * unit);
        mtmStrategy.setTotalAssets(1_375 * unit);
        emit log("pending gain with locks");
        _floors();
        assertTrue(vm.revertToState(snapshot));
        vm.warp(block.timestamp + 2 days);
        mtmStrategy.setTotalAssets(1_150 * unit);
        emit log("pending loss with locks");
        _floors();
        assertTrue(vm.revertToState(snapshot));
        accounting.setValuationGracePeriod(0);
        cdo.setValuationKeeper(address(this));
        cdo.setValuationPrice(0.9e18);
        cdo.setActionStates(address(jrt), true, true);
        emit log("valuation loss with locks");
        _floors();
    }

    function test_continuous6Floors() public { _matrix(Kind.Continuous, 6); }
    function test_continuous18Floors() public { _matrix(Kind.Continuous, 18); }
    function test_discrete6Floors() public { _matrix(Kind.Discrete, 6); }
    function test_discrete18Floors() public { _matrix(Kind.Discrete, 18); }
    function test_dys6Floors() public { _matrix(Kind.DYS, 6); }
    function test_dys18Floors() public { _matrix(Kind.DYS, 18); }
    function test_mtm6Floors() public { _matrix(Kind.MTM, 6); }
    function test_mtm18Floors() public { _matrix(Kind.MTM, 18); }
    function test_continuous6NavChanges() public { _navChanges(Kind.Continuous, 6); }
    function test_continuous18NavChanges() public { _navChanges(Kind.Continuous, 18); }
    function test_discrete6NavChanges() public { _navChanges(Kind.Discrete, 6); }
    function test_discrete18NavChanges() public { _navChanges(Kind.Discrete, 18); }
    function test_dys6NavChanges() public { _navChanges(Kind.DYS, 6); }
    function test_dys18NavChanges() public { _navChanges(Kind.DYS, 18); }
    function test_mtm6NavChanges() public { _navChanges(Kind.MTM, 6); }
    function test_mtm18NavChanges() public { _navChanges(Kind.MTM, 18); }
}
