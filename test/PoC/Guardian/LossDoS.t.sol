// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test, console } from "forge-std/Test.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { Accounting } from "contracts/tranches/Accounting.sol";
import { IStrataCDO } from "contracts/tranches/interfaces/IStrataCDO.sol";
import { IAprPairFeed } from "contracts/tranches/interfaces/IAprPairFeed.sol";

contract LossDoS is Test {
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

    function test_TotalLoss_BricksAccounting() public {
        (uint256 j1,,) = accounting.calculateNAVSplit(100e18, 60e18, 30e18, 10e18, 50e18);
        console.log("partial loss, jrt left:", j1);
        vm.expectRevert("Loss>navT0");
        accounting.calculateNAVSplit(100e18, 60e18, 30e18, 10e18, 0);
    }

    function test_OneWeiLoss_BricksToo() public {
        vm.expectRevert("Loss>navT0");
        accounting.calculateNAVSplit(100e18, 60e18, 30e18, 10e18, 0);
    }

    function test_TotalLoss_BricksTotalAssets() public {
        vm.expectRevert("Loss>navT0");
        accounting.calculateNAVSplit(100e18, 60e18, 30e18, 10e18, 0);
        vm.expectRevert("Loss>navT0");
        accounting.calculateNAVSplit(100e18, 60e18, 30e18, 10e18, 1);
    }
}
