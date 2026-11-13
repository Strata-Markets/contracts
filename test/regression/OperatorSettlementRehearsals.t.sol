// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {ZeroEpochDepegSettlementTest} from "../PoC/Cyfrin/ZeroEpochDepegSettlement.t.sol";
import {TerminalJuniorDustRecoveryTest, ITerminalRecovery} from "../PoC/Cyfrin/TerminalJuniorDustRecovery.t.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

/// @notice OPS-01: operator-owned epoch switch; fresh settlement and funding are separate steps.
contract OperatorZeroEpochRehearsalTest is ZeroEpochDepegSettlementTest {
    function test_ops_interruptionAfterEpochSwitchRequiresCheckpointAndFunding() public {
        cdo.setActionStates(address(0), false, false);
        vm.warp(block.timestamp + 12 hours);
        strategy.setLive(1900e18);
        _checkpoint();
        uint256 oldClaim = accounting.insuranceAmount();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", alice));
        strategy.setEpochDuration(0);
        assertEq(strategy.epochDuration(), 1 days);
        strategy.setEpochDuration(0);
        assertEq(accounting.nav(), 2000e18, "switch alone does not execute accounting");
        assertEq(accounting.insuranceAmount(), oldClaim);
        assertEq(srt.maxRedeem(bob), 0);
        // Resume after the workflow was interrupted between switching and checkpointing.
        vm.warp(block.timestamp + 1 hours);
        accounting.onAprChanged(); // Authorized keeper path, not impersonating the tranche.
        assertEq(accounting.nav(), 1900e18);
        assertEq(accounting.lastReconciliation(), block.timestamp);
        assertEq(accounting.insuranceAmount(), 601e18);
        assertEq(accounting.srtPnLProjected(), 0);
        uint256 capacity = pool.capacity();
        accounting.onAprChanged();
        assertEq(pool.capacity(), capacity, "retry does not allocate twice");
        assertEq(vault.fundedCoverage(), 0);
        uint256 amount = accounting.insuranceAmount() * 4 / 10;
        coverage.mint(address(this), amount);
        coverage.approve(address(cdo), amount);
        cdo.fundInsuranceClaim(address(coverage), amount);
        assertEq(srt.maxRedeem(bob), 0, "funding does not reopen withdrawals");
        cdo.setActionStates(address(srt), false, true);
        uint256 shares = srt.balanceOf(bob) / 10;
        vm.prank(bob);
        srt.redeem(shares, bob, bob);
        assertGt(coverage.balanceOf(bob), 0);
        assertEq(accounting.jrtBaseNav() + accounting.srtBaseNav() + accounting.reserveNav()
            + accounting.underwriterFeeNav(), accounting.nav() + accounting.insuranceAmount());
    }
}

/// @notice OPS-01: owner recovery batch is all-or-nothing, including final restoration.
/// @dev Uses a seeded terminal state and a mock CDO; real TransparentUpgradeableProxy and ProxyAdmin.
contract OperatorRecoveryUpgradeRehearsalTest is TerminalJuniorDustRecoveryTest {
    event Upgraded(address indexed implementation);
    event TerminalJuniorDustSettled(uint256 amount);

    function batchWithFailedRestoration() external {
        require(msg.sender == address(this));
        _upgrade(recovery);
        ITerminalRecovery(address(accounting)).settleTerminalJuniorDust();
        _upgrade(address(0)); // A failing final step must roll back the successful repair too.
    }
    function test_ops_recoveryBatchFailureRollsBackThenRetryRestoresImplementation() public {
        for (uint256 variant = 2; variant < 4; ++variant) {
            _deploy(variant);
            vm.prank(address(0xBAD));
            vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", address(0xBAD)));
            admin.upgradeAndCall(ITransparentUpgradeableProxy(address(accounting)), recovery, "");
            vm.expectRevert(abi.encodeWithSignature("ERC1967InvalidImplementation(address)", address(0)));
            this.batchWithFailedRestoration();
            assertEq(address(uint160(uint256(vm.load(address(accounting), IMPLEMENTATION_SLOT)))), original);
            assertEq(accounting.insuranceAmount(), 500e18);
            assertEq(accounting.jrtBaseNav(), 1e18);
            // Recovery as upgrade calldata has ProxyAdmin as caller, not the owner.
            vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", address(admin)));
            admin.upgradeAndCall(ITransparentUpgradeableProxy(address(accounting)), recovery,
                abi.encodeCall(ITerminalRecovery.settleTerminalJuniorDust, ()));
            vm.expectEmit(true, false, false, true, address(accounting));
            emit Upgraded(recovery);
            vm.expectEmit(false, false, false, true, address(accounting));
            emit TerminalJuniorDustSettled(1e18);
            vm.expectEmit(true, false, false, true, address(accounting));
            emit Upgraded(original);
            assertEq(this.recoverAtomically(), 1e18);
            assertEq(address(uint160(uint256(vm.load(address(accounting), IMPLEMENTATION_SLOT)))), original);
            accounting.setValuationPrice(1e18);
            accounting.updateAccounting();
            assertEq(accounting.insuranceAmount(), 0);
        }
    }
}
