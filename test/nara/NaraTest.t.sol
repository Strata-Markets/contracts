// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {NaraDeploy} from "./NaraDeploy.t.sol";
import {INaraUSDPlus} from "../../contracts/tranches/strategies/nara/INaraUSDPlus.sol";
import {ICooldown} from "../../contracts/tranches/interfaces/cooldown/ICooldown.sol";

/**
 * @title NaraTest
 * @notice Unit tests for the NaraUSD+ Strategy
 * @dev Covers deposit, withdrawal and cooldown flows for both NaraUSD and NaraUSD+
 */
contract NaraTest is NaraDeploy {
    // Test users
    address public alice;
    address public bob;

    // Test amounts
    uint256 constant INITIAL_BALANCE = 10000 ether;
    uint256 constant DEPOSIT_AMOUNT = 1000 ether;
    uint256 constant MIN_SHARES = 1 ether;

    function setUp() public override {
        super.setUp();

        alice = makeAddr("alice");
        bob = makeAddr("bob");

        _deployStrataStack();

        // Mint NaraUSD to test users
        _mintNaraUSD(alice, INITIAL_BALANCE);
        _mintNaraUSD(bob, INITIAL_BALANCE);
    }

    /*//////////////////////////////////////////////////////////////
                            DEPOSIT TESTS
    //////////////////////////////////////////////////////////////*/

    function test_DepositNaraUSD_ToJrtVault() public {
        vm.startPrank(alice);

        uint256 balanceBefore = IERC20(NARA_USD).balanceOf(alice);

        // Approve and deposit NaraUSD into JRT vault
        IERC20(NARA_USD).approve(address(jrtVault), DEPOSIT_AMOUNT);
        uint256 shares = jrtVault.deposit(NARA_USD, DEPOSIT_AMOUNT, alice);

        // Verify shares received
        assertGt(shares, 0, "Should receive shares");
        assertEq(jrtVault.balanceOf(alice), shares, "Alice should have shares");

        // Verify NaraUSD was transferred
        uint256 balanceAfter = IERC20(NARA_USD).balanceOf(alice);
        assertEq(balanceBefore - balanceAfter, DEPOSIT_AMOUNT, "NaraUSD should be transferred");

        // Verify NaraUSD+ was staked in strategy
        uint256 strategyBalance = IERC4626(NARA_USD_PLUS).balanceOf(address(strategy));
        uint256 expectedShares = IERC4626(NARA_USD_PLUS).previewDeposit(DEPOSIT_AMOUNT);
        assertEq(strategyBalance, expectedShares, "Strategy should have deposited NaraUSD");

        vm.stopPrank();
    }

    function test_DepositNaraUSD_ToSrtVault() public {
        // First deposit to JRT to meet minimum ratio requirements
        _depositToJrt(alice, DEPOSIT_AMOUNT * 2);

        vm.startPrank(alice);

        uint256 balanceBefore = IERC20(NARA_USD).balanceOf(alice);

        // Approve and deposit NaraUSD into SRT vault
        IERC20(NARA_USD).approve(address(srtVault), DEPOSIT_AMOUNT);
        uint256 shares = srtVault.deposit(NARA_USD, DEPOSIT_AMOUNT, alice);

        // Verify shares received
        assertGt(shares, 0, "Should receive shares");
        assertEq(srtVault.balanceOf(alice), shares, "Alice should have shares");

        // Verify NaraUSD was transferred
        uint256 balanceAfter = IERC20(NARA_USD).balanceOf(alice);
        assertEq(balanceBefore - balanceAfter, DEPOSIT_AMOUNT, "NaraUSD should be transferred");

        uint256 strategyBalance = IERC4626(NARA_USD_PLUS).balanceOf(address(strategy));
        uint256 expectedShares = IERC4626(NARA_USD_PLUS).previewDeposit(3 * DEPOSIT_AMOUNT);
        assertEq(strategyBalance, expectedShares, "Strategy should have deposited NaraUSD");

        vm.stopPrank();
    }

    function test_DepositNaraUSDPlus_ToJrtVault() public {
        // First stake NaraUSD to get NaraUSD+
        uint256 naraUSDPlusAmount = _stakeNaraUSDForNaraUSDPlus(alice, DEPOSIT_AMOUNT);

        vm.startPrank(alice);

        // Approve and deposit NaraUSD+ into JRT vault
        IERC20(NARA_USD_PLUS).approve(address(jrtVault), naraUSDPlusAmount);
        uint256 shares = jrtVault.deposit(NARA_USD_PLUS, naraUSDPlusAmount, alice);

        // Verify shares received
        assertGt(shares, 0, "Should receive shares");
        assertEq(jrtVault.balanceOf(alice), shares, "Alice should have shares");

        vm.stopPrank();
    }

    function test_DepositToReceiver() public {
        vm.startPrank(alice);

        // Approve and deposit NaraUSD to Bob as receiver
        IERC20(NARA_USD).approve(address(jrtVault), DEPOSIT_AMOUNT);
        uint256 shares = jrtVault.deposit(NARA_USD, DEPOSIT_AMOUNT, bob);

        // Verify Bob received the shares
        assertEq(jrtVault.balanceOf(bob), shares, "Bob should have shares");
        assertEq(jrtVault.balanceOf(alice), 0, "Alice should have no shares");

        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                           WITHDRAW TESTS
    //////////////////////////////////////////////////////////////*/

    function test_WithdrawNaraUSD_FromJrtVault_NoCooldown() public {
        // Disable NaraUSD+ protocol cooldown for this test
        _disableNaraUSDPlusCooldown();

        _depositToJrt(alice, DEPOSIT_AMOUNT);

        vm.startPrank(alice);

        uint256 shares = jrtVault.balanceOf(alice);
        uint256 withdrawAmount = shares - MIN_SHARES;

        uint256 naraUSDBefore = IERC20(NARA_USD).balanceOf(alice);

        uint256 assetsReceived = jrtVault.redeem(NARA_USD, withdrawAmount, alice, alice);

        uint256 naraUSDAfter = IERC20(NARA_USD).balanceOf(alice);

        assertGt(assetsReceived, 0, "Should receive assets");
        assertEq(naraUSDAfter - naraUSDBefore, assetsReceived, "Alice NaraUSD balance should increase");
        assertEq(jrtVault.balanceOf(alice), MIN_SHARES, "Should have minimum shares left");

        vm.stopPrank();
    }

    function test_WithdrawNaraUSDPlus_FromJrtVault() public {
        _depositToJrt(alice, DEPOSIT_AMOUNT);

        vm.startPrank(alice);

        uint256 shares = jrtVault.balanceOf(alice);
        uint256 withdrawShares = shares - MIN_SHARES;
        assertEq(withdrawShares, DEPOSIT_AMOUNT - MIN_SHARES);

        uint256 naraUSDPlusBefore = IERC20(NARA_USD_PLUS).balanceOf(alice);
        assertEq(naraUSDPlusBefore, 0, "Alice has no NaraUSD+ before withdrawal");

        uint256 cooldownBalanceBefore = IERC20(NARA_USD_PLUS).balanceOf(address(erc20Cooldown));
        assertEq(cooldownBalanceBefore, 0, "Cooldown contract has no NaraUSD+ before withdrawal");

        // Withdraw as NaraUSD+ (goes through ERC20Cooldown with 7-day JRT cooldown)
        uint256 tokensReceived = jrtVault.redeem(NARA_USD_PLUS, withdrawShares, alice, alice);

        uint256 cooldownBalanceAfter = IERC20(NARA_USD_PLUS).balanceOf(address(erc20Cooldown));

        // 7 days cooldown is set for JRT
        assertEq(cooldownBalanceAfter - cooldownBalanceBefore, tokensReceived, "Cooldown contract should hold NaraUSD+");

        // Check alice pending balance in cooldown
        ICooldown.TBalanceState memory cooldownState = erc20Cooldown.balanceOf(IERC20(NARA_USD_PLUS), alice);
        assertEq(cooldownState.pending, tokensReceived, "Alice should have pending NaraUSD+ in cooldown");
        assertEq(cooldownState.claimable, 0, "Alice should have no claimable NaraUSD+ yet");
        assertEq(cooldownState.totalRequests, 1, "Alice should have one cooldown request");

        uint256 naraUSDPlusBeforeFinalize = IERC20(NARA_USD_PLUS).balanceOf(alice);

        // After cooldown period is over, claim
        vm.warp(block.timestamp + 7 days);

        cooldownState = erc20Cooldown.balanceOf(IERC20(NARA_USD_PLUS), alice);
        assertEq(cooldownState.claimable, tokensReceived, "Alice should have claimable NaraUSD+ after cooldown");

        uint256 claimed = erc20Cooldown.finalize(IERC20(NARA_USD_PLUS), alice);
        assertEq(claimed, tokensReceived, "Should claim NaraUSD+");

        uint256 naraUSDPlusAfterFinalize = IERC20(NARA_USD_PLUS).balanceOf(alice);
        assertEq(naraUSDPlusAfterFinalize - naraUSDPlusBeforeFinalize, claimed, "Should receive NaraUSD+ directly");
        assertEq(claimed, tokensReceived);
        vm.stopPrank();
    }

    function test_WithdrawNaraUSD_FromSrtVault_NoCooldown() public {
        _disableNaraUSDPlusCooldown();

        _depositToJrt(alice, DEPOSIT_AMOUNT * 2);
        _depositToSrt(alice, DEPOSIT_AMOUNT);

        vm.startPrank(alice);

        uint256 shares = srtVault.balanceOf(alice);
        uint256 withdrawShares = shares - MIN_SHARES;

        uint256 naraUSDBefore = IERC20(NARA_USD).balanceOf(alice);

        // SRT has 0 cooldown in our setup
        uint256 assetsReceived = srtVault.redeem(NARA_USD, withdrawShares, alice, alice);

        uint256 naraUSDAfter = IERC20(NARA_USD).balanceOf(alice);

        assertGt(assetsReceived, 0, "Should receive assets");
        assertEq(naraUSDAfter - naraUSDBefore, assetsReceived, "NaraUSD balance should increase");

        vm.stopPrank();
    }

    function test_WithdrawNaraUSD_FinalizeAfterCooldown() public {
        // Bob deposits to maintain liquidity (prevents MinSharesViolation)
        _depositToJrt(bob, DEPOSIT_AMOUNT);

        _depositToJrt(alice, DEPOSIT_AMOUNT);

        vm.startPrank(alice);

        uint256 shares = jrtVault.balanceOf(alice);
        uint256 withdrawShares = shares - MIN_SHARES;

        uint256 naraUSDBefore = IERC20(NARA_USD).balanceOf(alice);

        // Withdraw NaraUSD (goes through unstake cooldown)
        jrtVault.redeem(NARA_USD, withdrawShares, alice, alice);

        // NaraUSD should NOT be received immediately
        uint256 naraUSDAfter = IERC20(NARA_USD).balanceOf(alice);
        assertEq(naraUSDAfter, naraUSDBefore, "NaraUSD should not be received immediately");

        vm.stopPrank();

        // Check unstake cooldown balance
        (uint256 pending, uint256 claimable,,, uint256 totalRequests) = _getUnstakeCooldownBalance(alice);

        assertGt(pending, 0, "Should have pending amount in cooldown");
        assertEq(claimable, 0, "Should have no claimable amount yet");
        assertEq(totalRequests, 1, "Should have one request");

        // Get NaraUSD+ cooldown duration
        uint24 cooldownDuration = INaraUSDPlus(NARA_USD_PLUS).cooldownDuration();

        // Warp time past cooldown
        vm.warp(block.timestamp + cooldownDuration);

        // Check claimable amount
        (pending, claimable,,,) = _getUnstakeCooldownBalance(alice);
        assertEq(pending, 0, "Should have no pending amount");
        assertGt(claimable, 0, "Should have claimable amount");

        naraUSDBefore = IERC20(NARA_USD).balanceOf(alice);

        // Finalize the cooldown
        uint256 claimed = unstakeCooldown.finalize(IERC20(NARA_USD_PLUS), alice);
        console2.log("claimed", claimed);

        naraUSDAfter = IERC20(NARA_USD).balanceOf(alice);

        // Verify NaraUSD received
        assertGt(claimed, 0, "Should claim tokens");
        assertEq(naraUSDAfter - naraUSDBefore, claimed, "Should receive NaraUSD");
    }

    function test_WithdrawNaraUSDPlus_FromSrt_NoCooldown() public {
        _depositToJrt(alice, DEPOSIT_AMOUNT * 2);
        _depositToSrt(alice, DEPOSIT_AMOUNT);

        vm.startPrank(alice);

        uint256 shares = srtVault.balanceOf(alice);
        uint256 withdrawShares = shares - MIN_SHARES;

        uint256 naraUSDPlusBefore = IERC20(NARA_USD_PLUS).balanceOf(alice);

        // SRT has 0 cooldown, so NaraUSD+ should be received immediately
        uint256 tokensReceived = srtVault.redeem(NARA_USD_PLUS, withdrawShares, alice, alice);

        uint256 naraUSDPlusAfter = IERC20(NARA_USD_PLUS).balanceOf(alice);
        assertEq(naraUSDPlusAfter - naraUSDPlusBefore, tokensReceived, "Should receive NaraUSD+ directly");

        vm.stopPrank();
    }

    function test_MultipleWithdrawRequests() public {
        // Bob deposits to maintain liquidity
        _depositToJrt(bob, DEPOSIT_AMOUNT);

        _depositToJrt(alice, DEPOSIT_AMOUNT * 5);

        vm.startPrank(alice);

        uint256 withdrawAmount = DEPOSIT_AMOUNT;

        jrtVault.withdraw(NARA_USD, withdrawAmount, alice, alice);

        vm.warp(block.timestamp + 1 hours);

        jrtVault.withdraw(NARA_USD, withdrawAmount, alice, alice);

        vm.warp(block.timestamp + 1 hours);

        jrtVault.withdraw(NARA_USD, withdrawAmount, alice, alice);

        vm.stopPrank();

        // Check we have multiple pending requests
        (,,,, uint256 totalRequests) = _getUnstakeCooldownBalance(alice);
        assertEq(totalRequests, 3, "Should have 3 pending requests");

        // Warp past all cooldowns
        uint24 cooldownDuration = INaraUSDPlus(NARA_USD_PLUS).cooldownDuration();
        vm.warp(block.timestamp + cooldownDuration);

        // Finalize all
        uint256 claimed = unstakeCooldown.finalize(IERC20(NARA_USD_PLUS), alice);
        assertGt(claimed, 0, "Should claim all pending tokens");
        assertGe(claimed, DEPOSIT_AMOUNT * 3, "Should claim all pending tokens (including yield)");
    }

    /*//////////////////////////////////////////////////////////////
                            EDGE CASES
    //////////////////////////////////////////////////////////////*/

    function test_RevertOnZeroDeposit() public {
        vm.startPrank(alice);
        IERC20(NARA_USD).approve(address(jrtVault), 1);

        vm.expectRevert();
        jrtVault.deposit(NARA_USD, 0, alice);

        vm.stopPrank();
    }

    function test_RevertOnExceedingMaxWithdraw() public {
        _depositToJrt(alice, DEPOSIT_AMOUNT);

        vm.startPrank(alice);

        uint256 maxWithdraw = jrtVault.maxWithdraw(alice);

        vm.expectRevert();
        jrtVault.withdraw(NARA_USD, maxWithdraw + 1 ether, alice, alice);

        vm.stopPrank();
    }

    function test_TotalAssets() public {
        _depositToJrt(alice, DEPOSIT_AMOUNT);
        _depositToJrt(bob, DEPOSIT_AMOUNT);

        uint256 totalAssets = strategy.totalAssets();
        assertGt(totalAssets, 0, "Total assets should be positive");

        // Total assets should be approximately equal to deposits
        assertApproxEqRel(totalAssets, DEPOSIT_AMOUNT * 2, 0.01e18, "Total assets should match deposits");
    }

    /*//////////////////////////////////////////////////////////////
                            HELPERS
    //////////////////////////////////////////////////////////////*/

    function _mintNaraUSD(address to, uint256 amount) internal {
        deal(NARA_USD, to, amount);
    }

    function _stakeNaraUSDForNaraUSDPlus(address user, uint256 naraUSDAmount) internal returns (uint256 naraUSDPlusAmount) {
        vm.startPrank(user);

        IERC20(NARA_USD).approve(NARA_USD_PLUS, naraUSDAmount);
        naraUSDPlusAmount = IERC4626(NARA_USD_PLUS).deposit(naraUSDAmount, user);

        vm.stopPrank();
    }

    function _depositToJrt(address user, uint256 amount) internal {
        vm.startPrank(user);

        IERC20(NARA_USD).approve(address(jrtVault), amount);
        jrtVault.deposit(NARA_USD, amount, user);

        vm.stopPrank();
    }

    function _depositToSrt(address user, uint256 amount) internal {
        vm.startPrank(user);

        IERC20(NARA_USD).approve(address(srtVault), amount);
        srtVault.deposit(NARA_USD, amount, user);

        vm.stopPrank();
    }

    function _disableNaraUSDPlusCooldown() internal {
        address admin = _getNaraUSDPlusAdmin();

        vm.startPrank(admin);

        (bool success,) = NARA_USD_PLUS.call(abi.encodeWithSignature("setCooldownDuration(uint24)", uint24(0)));
        require(success, "Failed to disable cooldown");

        vm.stopPrank();

        assertEq(INaraUSDPlus(NARA_USD_PLUS).cooldownDuration(), 0, "Cooldown should be disabled");
    }

    function _getNaraUSDPlusAdmin() internal view returns (address) {
        address currentAdmin = 0xaB05c0DB9D26e96A9dcEDCAFCA23341316F6fe6F;
        (bool success, bytes memory data) = NARA_USD_PLUS.staticcall(
            abi.encodeWithSignature("hasRole(bytes32,address)", bytes32(0), currentAdmin)
        );
        if (success && abi.decode(data, (bool))) {
            return currentAdmin;
        }
        return 0xfd8b2FC9b759Db3bCb8f713224e17119Dd9d3671;
    }

    function _getUnstakeCooldownBalance(address user)
        internal
        view
        returns (
            uint256 pending,
            uint256 claimable,
            uint256 nextUnlockAt,
            uint256 nextUnlockAmount,
            uint256 totalRequests
        )
    {
        ICooldown.TBalanceState memory state = unstakeCooldown.balanceOf(IERC20(NARA_USD_PLUS), user);
        return (state.pending, state.claimable, state.nextUnlockAt, state.nextUnlockAmount, state.totalRequests);
    }
}
