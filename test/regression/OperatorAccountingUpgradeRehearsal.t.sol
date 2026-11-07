// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TransparentUpgradeableProxy, ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {DiscreteAccounting} from "../../contracts/tranches/DiscreteAccounting.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {AccessControlManager} from "../../contracts/governance/AccessControlManager.sol";
import {RiskPremiumPower} from "../../contracts/tranches/accounting/premium/RiskPremiumPower.sol";
import {IRiskPremiumModel} from "../../contracts/tranches/accounting/premium/IRiskPremiumModel.sol";
import {IStrataCDO} from "../../contracts/tranches/interfaces/IStrataCDO.sol";
import {IAprPairFeed} from "../../contracts/tranches/interfaces/IAprPairFeed.sol";

/// @notice OPS-01: reconcile Discrete under its old model, migrate, then install the matching model atomically.
/// @dev Mock CDO snapshots isolate upgrade ordering; deployed-market smoke coverage lives in MHyperDYSUpgradeFork.
contract OperatorAccountingUpgradeRehearsalTest is Test {
    bytes32 constant ADMIN_SLOT = bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1);
    bytes32 constant IMPLEMENTATION_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
    DiscreteAccounting old;
    ProxyAdmin admin;
    address original;
    address replacement;
    RiskPremiumPower model;
    uint256 assets;

    function totalStrategyAssets() external view returns (uint256) { return assets; }
    function totalStrategyAssets(uint256, uint256) external view returns (uint256) { return assets; }
    function totalStrategyAssetsSnapshot(uint256, uint256) external view returns (uint256, uint256, uint256, uint256) {
        return (assets, block.timestamp, assets, block.timestamp);
    }
    function strategy() external pure returns (address) { return address(0); }
    function _deploy(bool mtm) internal {
        vm.warp(1_750_000_000);
        assets = 0;
        AccessControlManager acm = new AccessControlManager(address(this));
        acm.grantRole(keccak256("UPDATER_FEED_ROLE"), address(this));
        acm.grantRole(keccak256("UPDATER_STRAT_CONFIG_ROLE"), address(this));
        original = address(new DiscreteAccounting(18, true));
        old = DiscreteAccounting(address(new TransparentUpgradeableProxy(original, address(this),
            abi.encodeCall(DiscreteAccounting.initialize, (address(this), address(acm), IStrataCDO(address(this)), IAprPairFeed(address(0)))))));
        admin = ProxyAdmin(address(uint160(uint256(vm.load(address(old), ADMIN_SLOT)))));
        assets = 2000e18;
        old.updateBalanceFlow(1000e18, 0, 1000e18, 0);
        model = new RiskPremiumPower(old.riskX(), old.riskY(), old.riskK());
        replacement = mtm ? address(new MTMAccounting(18, false, true, false, true, true, true))
            : address(new DYSAccounting(18, false, true, false, true, true));
        vm.warp(block.timestamp + 1 days);
        assets += 100e18;
    }
    function upgradeBatch(bool failModel) external {
        require(msg.sender == address(this));
        old.onAprChanged();
        require(old.nav() == assets && old.lastReconciliation() == block.timestamp, "MustReconcile");
        admin.upgradeAndCall(ITransparentUpgradeableProxy(address(old)), replacement,
            abi.encodeCall(DYSAccounting.initializeV3, ()));
        DYSAccounting(address(old)).setRiskModel(failModel ? IRiskPremiumModel(address(0xBAD)) : model);
    }
    function test_ops_atomicMigrationFailureAndRetryBothEngines() public {
        for (uint256 i; i < 2; ++i) {
            _deploy(i == 1);
            uint256 senior = old.srtBaseNav();
            vm.expectRevert(); // Invalid model after upgrade rolls the entire batch back.
            this.upgradeBatch(true);
            assertEq(address(uint160(uint256(vm.load(address(old), IMPLEMENTATION_SLOT)))), original);
            assertEq(old.nav(), 2000e18);
            assertEq(old.srtBaseNav(), senior);
            vm.recordLogs();
            this.upgradeBatch(false);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            uint256 reconciled;
            uint256 upgraded;
            uint256 installed;
            for (uint256 n; n < logs.length; ++n) {
                if (logs[n].emitter != address(old)) { continue; }
                bytes32 topic = logs[n].topics[0];
                if (topic == keccak256("Reconciled(uint256,uint256,uint256,uint256,uint256,uint256,uint256)") && reconciled == 0) { reconciled = n + 1; }
                if (topic == keccak256("Upgraded(address)")) { upgraded = n + 1; }
                if (topic == keccak256("RiskModelChanged(address)")) { installed = n + 1; }
            }
            assertGt(reconciled, 0);
            assertGt(upgraded, reconciled);
            assertGt(installed, upgraded);
            DYSAccounting current = DYSAccounting(address(old));
            assertEq(address(current.riskPremiumModel()), address(model));
            assertEq(current.nav(), assets);
            assertEq(current.srtPnLProjected(), 0);
            assertEq(current.jrtBaseNav() + current.srtBaseNav() + current.reserveNav() + current.underwriterFeeNav(), current.nav() + current.insuranceAmount());
            vm.expectRevert(abi.encodeWithSignature("InvalidInitialization()"));
            current.initializeV3();
            // Next epoch remains usable after the interrupted batch was retried.
            vm.warp(block.timestamp + 1 days);
            assets += 20e18;
            current.onAprChanged();
            assertEq(current.nav(), assets);
        }
    }
}
