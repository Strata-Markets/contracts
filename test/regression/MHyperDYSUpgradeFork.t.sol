// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {UD60x18} from "@prb/math/src/ud60x18/ValueType.sol";
import {StrataCDO} from "../../contracts/tranches/StrataCDO.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MidasStrategy} from "../../contracts/tranches/strategies/midas/MidasStrategy.sol";
import {RiskPremiumPower} from "../../contracts/tranches/accounting/premium/RiskPremiumPower.sol";
import {AccessControlManager} from "../../contracts/governance/AccessControlManager.sol";
import {ICooldown} from "../../contracts/tranches/interfaces/cooldown/ICooldown.sol";

interface IMHyperUpgradeTranche is IERC20 {
    function deposit(address token, uint256 amount, address receiver) external returns (uint256);
    function redeem(address token, uint256 shares, address receiver, address owner) external returns (uint256);
}
interface IMHyperLegacyAccounting {
    function riskX() external view returns (UD60x18);
    function riskY() external view returns (UD60x18);
    function riskK() external view returns (UD60x18);
    function nav() external view returns (uint256);
    function updateAccounting() external;
}

/// @notice Real mHYPER routes before/after an accounting-only upgrade at block 26,357,000.
/// @dev Run with MAINNET_RPC_URL and --isolate: each external action gets its own gas context.
///      Gas snapshots exclude transaction intrinsic gas. Only user token funding and the later
///      distribution oracle observation are synthetic; CDO, tranches and strategy remain deployed code.
contract MHyperDYSUpgradeForkTest is Test {
    uint256 constant FORK_BLOCK = 26_357_000;
    // deployments/mhyper/deployments-eth.json
    address constant ACCOUNTING = 0xAf32D44D510B82b64f13602f4A22c6A7FfF2b228;
    address constant CDO = 0x39C7E67b25fB14eAec8717B20664C2E35327e6cf;
    address constant STRATEGY = 0x8071500D237A8da2a2a020419d7BB5f8e2Fd184d;
    bytes32 constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
    uint256 constant DEPOSIT = 100e18;
    StrataCDO cdo;
    MidasStrategy strategy;
    IERC20 token;
    IMHyperUpgradeTranche junior;
    IMHyperUpgradeTranche senior;
    address user;

    function setUp() public {
        vm.createSelectFork(vm.envString("MAINNET_RPC_URL"), FORK_BLOCK);
        cdo = StrataCDO(CDO);
        strategy = MidasStrategy(STRATEGY);
        assertEq(address(cdo.accounting()), ACCOUNTING);
        assertEq(address(cdo.strategy()), STRATEGY);
        junior = IMHyperUpgradeTranche(address(cdo.jrtVault()));
        senior = IMHyperUpgradeTranche(address(cdo.srtVault()));
        token = IERC20(address(strategy.mToken()));
        user = makeAddr("mHYPER upgrade user");
        deal(address(token), user, 1000e18);
        vm.startPrank(user);
        token.approve(address(junior), type(uint256).max);
        token.approve(address(senior), type(uint256).max);
        vm.stopPrank();
    }

    function _deposit(IMHyperUpgradeTranche tranche, string memory label) internal returns (uint256 shares, uint256 gasUsed) {
        uint256 balance = token.balanceOf(user);
        uint256 held = token.balanceOf(STRATEGY);
        uint256 owned = tranche.balanceOf(user);
        vm.prank(user);
        shares = tranche.deposit(address(token), DEPOSIT, user);
        gasUsed = vm.snapshotGasLastCall(label);
        assertGt(shares, 0);
        assertEq(tranche.balanceOf(user), owned + shares);
        assertEq(balance - token.balanceOf(user), DEPOSIT);
        assertEq(token.balanceOf(STRATEGY) - held, DEPOSIT);
    }

    function _redeem(IMHyperUpgradeTranche tranche, uint256 shares, string memory label) internal returns (uint256 gasUsed) {
        uint256 owned = tranche.balanceOf(user);
        uint256 held = token.balanceOf(STRATEGY);
        uint256 received = _receivedOrPending();
        vm.prank(user);
        uint256 out = tranche.redeem(address(token), shares / 2, user, user);
        gasUsed = vm.snapshotGasLastCall(label);
        assertGt(out, 0);
        assertEq(tranche.balanceOf(user), owned - shares / 2);
        assertEq(held - token.balanceOf(STRATEGY), out, "meta tokens leave strategy");
        assertEq(_receivedOrPending() - received, out, "user receives tokens or backed cooldown credit");
    }

    function _receivedOrPending() internal view returns (uint256) {
        ICooldown.TBalanceState memory pending = strategy.erc20Cooldown().balanceOf(token, user);
        return token.balanceOf(user) + pending.pending + pending.claimable;
    }

    function _flows(string memory phase) internal returns (uint256[4] memory gasUsed) {
        // Both implementations accrue the same one-hour interval without an oracle distribution.
        vm.warp(block.timestamp + 1 hours);
        uint256 jShares;
        uint256 sShares;
        (jShares, gasUsed[0]) = _deposit(junior, string.concat(phase, " Junior deposit"));
        (sShares, gasUsed[1]) = _deposit(senior, string.concat(phase, " Senior deposit"));
        gasUsed[2] = _redeem(junior, jShares, string.concat(phase, " Junior redeem"));
        gasUsed[3] = _redeem(senior, sShares, string.concat(phase, " Senior redeem"));
        // Verify eventual token receipt without changing the comparison's clock or market state.
        uint256 snapshot = vm.snapshotState();
        ICooldown.TBalanceState memory pending = strategy.erc20Cooldown().balanceOf(token, user);
        uint256 owed = pending.pending + pending.claimable;
        if (owed > 0) {
            uint256 balance = token.balanceOf(user);
            vm.warp(block.timestamp + Math.max(strategy.mTokenCooldownJrt(), strategy.mTokenCooldownSrt()) + 1);
            strategy.erc20Cooldown().finalize(token, user);
            assertEq(token.balanceOf(user) - balance, owed, "cooldown delivers redeemed mHYPER");
        }
        vm.revertToState(snapshot);
    }

    function _upgrade() internal {
        IMHyperLegacyAccounting old = IMHyperLegacyAccounting(ACCOUNTING);
        RiskPremiumPower model = new RiskPremiumPower(old.riskX(), old.riskY(), old.riskK());
        vm.prank(CDO);
        old.updateAccounting();
        uint256 navBefore = old.nav();
        DYSAccounting implementation = new DYSAccounting(6, true, true, false, false, true);
        ProxyAdmin admin = ProxyAdmin(address(uint160(uint256(vm.load(ACCOUNTING, ADMIN_SLOT)))));
        vm.prank(admin.owner());
        admin.upgradeAndCall(ITransparentUpgradeableProxy(ACCOUNTING), address(implementation),
            abi.encodeCall(DYSAccounting.initializeV3, ()));
        DYSAccounting dys = DYSAccounting(ACCOUNTING);
        assertEq(dys.nav(), navBefore);
        AccessControlManager acm = AccessControlManager(address(dys.acm()));
        address operator = dys.owner();
        bytes32 role = keccak256("UPDATER_STRAT_CONFIG_ROLE");
        if (!acm.hasRole(role, operator)) {
            assertTrue(acm.hasRole(bytes32(0), operator));
            vm.prank(operator);
            acm.grantRole(role, operator);
        }
        vm.prank(operator);
        dys.setRiskModel(model);
        assertTrue(dys.useBenchmarkProjection());
        assertFalse(dys.useRatesForReconciliation());
        assertFalse(dys.useJuniorCoversPaidSrtProjection());
        assertTrue(dys.useConservativePrice());
        _conservation();
    }

    function _conservation() internal view {
        DYSAccounting dys = DYSAccounting(ACCOUNTING);
        assertEq(dys.jrtBaseNav() + dys.srtBaseNav() + dys.reserveNav() + dys.underwriterFeeNav(),
            dys.nav() + dys.insuranceAmount());
    }

    function test_metaFlowsUpgradeGasAndDistribution() public {
        vm.prank(CDO);
        IMHyperLegacyAccounting(ACCOUNTING).updateAccounting();
        // Identical opening state/amounts for gas comparison, avoiding changed balances/allowances.
        uint256 baseline = vm.snapshotState();
        uint256[4] memory beforeGas = _flows("Discrete");
        vm.revertToState(baseline);
        _upgrade();
        uint256[4] memory afterGas = _flows("DYS");
        for (uint256 i; i < 4; ++i) {
            emit log_named_uint("action: J deposit / S deposit / J redeem / S redeem", i);
            emit log_named_uint("Discrete gas", beforeGas[i]);
            emit log_named_uint("DYS gas", afterGas[i]);
            emit log_named_int("gas delta", int256(afterGas[i]) - int256(beforeGas[i]));
            emit log_named_int("delta bps", (int256(afterGas[i]) - int256(beforeGas[i])) * 10_000 / int256(beforeGas[i]));
        }
        _conservation();
        DYSAccounting dys = DYSAccounting(ACCOUNTING);
        uint256 navBefore = dys.nav();
        uint256 anchor = dys.lastReconciliation();
        uint256 watermark = dys.feeWatermarkNav();
        uint256 reserve = dys.reserveNav();
        uint256 feeRate = dys.reserveBps();
        uint256 juniorBefore = dys.jrtBaseNav();
        uint256 seniorBefore = dys.srtBaseNav();
        (uint80 round, int256 price,,,) = strategy.oracle().latestRoundData();
        vm.warp(block.timestamp + 1 days);
        // A distribution is represented by a 1% mHYPER exchange-rate increase in a new oracle round.
        vm.mockCall(address(strategy.oracle()), abi.encodeWithSignature("latestRoundData()"),
            abi.encode(round + 1, price * 101 / 100, block.timestamp, block.timestamp, round + 1));
        uint256 fresh = strategy.totalAssets();
        assertGt(fresh, navBefore);
        uint256 incoming = strategy.convertToAssets(address(token), DEPOSIT, Math.Rounding.Floor);
        (, uint256 distributionGas) = _deposit(junior, "DYS Junior distribution reconciliation deposit");
        emit log_named_uint("DYS distribution reconciliation deposit gas", distributionGas);
        assertEq(dys.nav(), fresh + incoming, "deposit reconciles updated mHYPER price first");
        assertGt(dys.lastReconciliation(), anchor);
        assertEq(dys.lastReconciliation(), block.timestamp);
        assertEq(dys.srtPnLProjected(), 0, "reconciliation unwinds projection");
        assertGt(dys.jrtBaseNav() - incoming, juniorBefore, "distribution increases existing Junior NAV");
        assertGe(dys.srtBaseNav(), seniorBefore, "Senior retains accrued entitlement");
        assertEq(dys.reserveNav() - reserve,
            Math.min(fresh - navBefore, Math.saturatingSub(fresh, watermark)) * feeRate / 1e18,
            "distribution performance fee follows the watermark");
        _conservation();
    }
}
