// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
import { Test } from "forge-std/Test.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { Accounting } from "contracts/tranches/Accounting.sol";
import { IStrataCDO } from "contracts/tranches/interfaces/IStrataCDO.sol";
import { IAprPairFeed } from "contracts/tranches/interfaces/IAprPairFeed.sol";

contract SmallJrtDoS is Test {
    Accounting accounting;
    function setUp() public {
        Accounting impl = new Accounting(18);
        bytes memory init = abi.encodeCall(
            Accounting.initialize,
            (address(this), address(0x1234), IStrataCDO(address(0)), IAprPairFeed(address(0)))
        );
        ERC1967Proxy proxy = new ERC1967Proxy(address(impl), init);
        accounting = Accounting(address(proxy));
    }
    function test_SmallJrt_HalfToken_BricksOn1WeiLoss() public {
        // JRT = 0.5 token, pierde solo 1 wei, SRT = 0
        vm.expectRevert("Loss>navT0");
        accounting.calculateNAVSplit(0.5e18, 0.5e18, 0, 0, 0.5e18 - 1);
    }
    function test_SmallJrt_JustBelowOneToken_Bricks() public {
        vm.expectRevert("Loss>navT0");
        accounting.calculateNAVSplit(1e18 - 1, 1e18 - 1, 0, 0, 1e18 - 2);
    }
}
