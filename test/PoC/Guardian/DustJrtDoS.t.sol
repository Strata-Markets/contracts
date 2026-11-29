// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
import { Test } from "forge-std/Test.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { Accounting } from "contracts/tranches/Accounting.sol";
import { IStrataCDO } from "contracts/tranches/interfaces/IStrataCDO.sol";
import { IAprPairFeed } from "contracts/tranches/interfaces/IAprPairFeed.sol";

contract DustJrtDoS is Test {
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
    function test_DustJrt_1Wei_Bricks() public {
        // navT0=1, jrt=1, srt=0, reserve=0, navT1=0
        // jrtLoss = min(1-1, 1) = 0, queda loss=1 sin cubrir
        // srtLoss = 0 != 1 -> revert "Loss>navT0"
        vm.expectRevert("Loss>navT0");
        accounting.calculateNAVSplit(1, 1, 0, 0, 0);
    }
    function test_DustJrt_PartialLoss_Bricks() public {
        // navT0=101, jrt=1, srt=100, reserve=0, navT1=0
        // jrtLoss = 0, srt solo cubre 100, falta 1 wei -> revert
        vm.expectRevert("Loss>navT0");
        accounting.calculateNAVSplit(101, 1, 100, 0, 0);
    }
    function test_DustJrt_NonZeroNavT1_Works() public {
        // Control: si queda 1 wei en navT1, SI pasa. Solo el 0 total + polvo falla.
        (uint256 j,,) = accounting.calculateNAVSplit(101, 1, 100, 0, 1);
        assertEq(j, 1);
    }
}
