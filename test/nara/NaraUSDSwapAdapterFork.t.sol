// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ISwapRouter} from "../../contracts/tranches/interfaces/ISwapRouter.sol";
import {NaraUSDSwapAdapter} from "../../contracts/tranches/strategies/nara/NaraUSDSwapAdapter.sol";

interface INaraUSDKeyring {
    function keyringAddress() external view returns (address);
    function keyringPolicyId() external view returns (uint256);
    function hasValidCredentials(address account) external view returns (bool);
    function mintFeeBps() external view returns (uint16);
}

/// @notice Runs NaraUSDSwapAdapter against the live NaraUSD on a mainnet fork
contract NaraUSDSwapAdapterForkTest is Test {
    address constant NARA_USD = 0x5C6263904CCFD3Bcf1aAa6e7063dDd29743b3Bb7;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    error KeyringCredentialInvalid(address account);

    NaraUSDSwapAdapter adapter;
    address recipient = makeAddr("recipient");

    function setUp() public {
        vm.createSelectFork(vm.envString("MAINNET_RPC_URL"));
        adapter = new NaraUSDSwapAdapter(NARA_USD);
        deal(USDC, address(this), 1_000e6);
        IERC20(USDC).approve(address(adapter), type(uint256).max);
    }

    function _params(uint256 amountIn) internal view returns (ISwapRouter.ExactInputSingleParams memory) {
        return ISwapRouter.ExactInputSingleParams({
            tokenIn: USDC,
            tokenOut: NARA_USD,
            fee: 0,
            recipient: recipient,
            deadline: block.timestamp,
            amountIn: amountIn,
            amountOutMinimum: 0,
            sqrtPriceLimitX96: 0
        });
    }

    /// @dev Keyring is checked on msg.sender of mintWithCollateral, which is the adapter
    function test_Fork_RevertsWhenAdapterNotKeyringApproved() public {
        assertTrue(INaraUSDKeyring(NARA_USD).keyringAddress() != address(0), "keyring disabled on mainnet");
        assertFalse(INaraUSDKeyring(NARA_USD).hasValidCredentials(address(adapter)));

        vm.expectRevert(abi.encodeWithSelector(KeyringCredentialInvalid.selector, address(adapter)));
        adapter.exactInputSingle(_params(1_000e6));
    }

    function test_Fork_MintsAndForwardsWhenAdapterApproved() public {
        // Stand-in for Nara whitelisting the adapter
        address keyring = INaraUSDKeyring(NARA_USD).keyringAddress();
        uint256 policyId = INaraUSDKeyring(NARA_USD).keyringPolicyId();
        vm.mockCall(
            keyring,
            abi.encodeWithSignature("checkCredential(uint256,address)", policyId, address(adapter)),
            abi.encode(true)
        );
        assertTrue(INaraUSDKeyring(NARA_USD).hasValidCredentials(address(adapter)));

        uint256 out = adapter.exactInputSingle(_params(1_000e6));

        uint256 fee = INaraUSDKeyring(NARA_USD).mintFeeBps();
        assertEq(out, 1_000e18 * (10_000 - fee) / 10_000, "6 -> 18 decimals, minus mint fee");
        assertEq(IERC20(NARA_USD).balanceOf(recipient), out, "minted NaraUSD forwarded to recipient");
        assertEq(IERC20(USDC).balanceOf(address(this)), 0, "all USDC pulled");
        assertEq(IERC20(USDC).balanceOf(address(adapter)), 0, "no USDC left in adapter");
        assertEq(IERC20(NARA_USD).balanceOf(address(adapter)), 0, "no NaraUSD left in adapter");
    }

    function test_RevertsOnUnexpectedTokenOut() public {
        ISwapRouter.ExactInputSingleParams memory p = _params(1_000e6);
        p.tokenOut = USDC;
        vm.expectRevert(bytes("UnexpectedTokenOut"));
        adapter.exactInputSingle(p);
    }
}
