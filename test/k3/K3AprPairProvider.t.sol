// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {AccessControlManager} from "../../contracts/governance/AccessControlManager.sol";
import {IAccessControlManager} from "../../contracts/governance/interfaces/IAccessControlManager.sol";
import {AprPairFeed} from "../../contracts/tranches/oracles/AprPairFeed.sol";
import {IAprPairFeed} from "../../contracts/tranches/interfaces/IAprPairFeed.sol";
import {K3AprPairProvider} from "../../contracts/tranches/strategies/k3/K3AprPairProvider.sol";

contract K3AprPairProviderTest is Test {
    bytes32 constant UPDATER_FEED_ROLE = keccak256("UPDATER_FEED_ROLE");

    AccessControlManager acm;
    K3AprPairProvider provider;
    address keeper = address(0xBEEF);
    address stranger = address(0xBAD);

    event BaseAPRUpdated(int64 oldApr, int64 newApr);
    event BaseAPRProjectedUpdated(int64 oldApr, int64 newApr);

    function setUp() public {
        vm.warp(10 days);
        acm = new AccessControlManager(address(this));
        acm.grantRole(UPDATER_FEED_ROLE, keeper);
        provider = new K3AprPairProvider(IAccessControlManager(address(acm)));
    }

    function testInitialAprsAreZero() public view {
        assertEq(provider.baseAPR(), 0);
        assertEq(provider.baseAPRProjected(), 0);
        assertEq(provider.getAPRbase(), 0);
        (int64 target, int64 base, uint64 timestamp) = provider.getAprPair();
        assertEq(target, 0);
        assertEq(base, 0);
        assertEq(timestamp, block.timestamp);
        (target, base, timestamp) = provider.getAprPairProjected();
        assertEq(target, 0);
        assertEq(base, 0);
        assertEq(timestamp, block.timestamp);
    }

    function testConstructorRejectsZeroAcm() public {
        vm.expectRevert("ZeroAddress");
        new K3AprPairProvider(IAccessControlManager(address(0)));
    }

    function testAccountingAndUiReadSeparateValues() public {
        vm.startPrank(keeper);
        provider.setBaseAPR(0.05e12);
        provider.setBaseAPRProjected(0.12e12);
        vm.stopPrank();

        (int64 target, int64 base,) = provider.getAprPair();
        assertEq(target, 0);
        assertEq(base, 0.05e12);
        assertEq(provider.getAPRbase(), 0.05e12);

        (int64 targetProjected, int64 baseProjected,) = provider.getAprPairProjected();
        assertEq(targetProjected, 0);
        assertEq(baseProjected, 0.12e12);
    }

    function testSettersAreIndependent() public {
        vm.prank(keeper);
        provider.setBaseAPRProjected(0.1e12);
        assertEq(provider.baseAPR(), 0);
        vm.prank(keeper);
        provider.setBaseAPR(0.03e12);
        assertEq(provider.baseAPRProjected(), 0.1e12);
        assertEq(provider.baseAPR(), 0.03e12);
    }

    function testSettersEmitOldAndNewValues() public {
        vm.startPrank(keeper);
        vm.expectEmit(address(provider));
        emit BaseAPRUpdated(0, 0.04e12);
        provider.setBaseAPR(0.04e12);
        vm.expectEmit(address(provider));
        emit BaseAPRUpdated(0.04e12, 0.02e12);
        provider.setBaseAPR(0.02e12);
        vm.expectEmit(address(provider));
        emit BaseAPRProjectedUpdated(0, 0.08e12);
        provider.setBaseAPRProjected(0.08e12);
        vm.stopPrank();
    }

    function testSettersRequireFeedUpdaterRole() public {
        vm.startPrank(stranger);
        vm.expectRevert(abi.encodeWithSelector(
            K3AprPairProvider.AccessControlUnauthorizedAccount.selector, stranger, UPDATER_FEED_ROLE
        ));
        provider.setBaseAPR(0.01e12);
        vm.expectRevert(abi.encodeWithSelector(
            K3AprPairProvider.AccessControlUnauthorizedAccount.selector, stranger, UPDATER_FEED_ROLE
        ));
        provider.setBaseAPRProjected(0.01e12);
        vm.stopPrank();
    }

    function testBounds() public {
        int64 max = provider.APR_MAX();
        assertEq(max, 0.4e12);
        vm.startPrank(keeper);
        provider.setBaseAPR(max);
        provider.setBaseAPRProjected(max);
        provider.setBaseAPR(0);
        provider.setBaseAPRProjected(0);

        vm.expectRevert(abi.encodeWithSelector(K3AprPairProvider.InvalidApr.selector, max + 1));
        provider.setBaseAPR(max + 1);
        vm.expectRevert(abi.encodeWithSelector(K3AprPairProvider.InvalidApr.selector, max + 1));
        provider.setBaseAPRProjected(max + 1);
        vm.expectRevert(abi.encodeWithSelector(K3AprPairProvider.InvalidApr.selector, int64(-1)));
        provider.setBaseAPR(-1);
        vm.expectRevert(abi.encodeWithSelector(K3AprPairProvider.InvalidApr.selector, int64(-1)));
        provider.setBaseAPRProjected(-1);
        vm.stopPrank();
    }

    /// The feed pulls the provider live (no pushed round), so the accounting sees baseAPR, not the UI value.
    function testFeedPullsConservativeBaseApr() public {
        AprPairFeed feed = AprPairFeed(address(new ERC1967Proxy(
            address(new AprPairFeed()),
            abi.encodeCall(AprPairFeed.initialize, (address(this), address(acm), provider, 4 hours, "K3 APR"))
        )));
        vm.startPrank(keeper);
        provider.setBaseAPR(0.06e12);
        provider.setBaseAPRProjected(0.15e12);
        vm.stopPrank();

        IAprPairFeed.TRound memory round = feed.latestRoundData();
        assertEq(round.aprTarget, 0);
        assertEq(round.aprBase, 0.06e12);
        assertEq(round.updatedAt, block.timestamp);

        // setProvider compatibility check accepts the provider
        feed.setProvider(provider);
    }
}
