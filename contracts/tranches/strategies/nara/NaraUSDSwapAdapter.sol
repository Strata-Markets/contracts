// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { ISwapRouter } from "../../interfaces/ISwapRouter.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface INaraUSD {
    /// @notice Mints NaraUSD using USDC or USDT collateral
    /// @param collateralAsset Address of the collateral (USDC or USDT)
    /// @param collateralAmount Amount of collateral to deposit
    /// @return naraUsdAmount Amount of NaraUSD minted
    function mintWithCollateral(
        address collateralAsset,
        uint256 collateralAmount
    ) external returns (uint256 naraUsdAmount);
}

contract NaraUSDSwapAdapter {

    address public immutable naraUSD;

    constructor(address naraUSD_) {
        naraUSD = naraUSD_;
    }

    function exactInputSingle(ISwapRouter.ExactInputSingleParams calldata params) external payable returns (uint256 amountOut) {
        require(params.tokenOut == naraUSD, "UnexpectedTokenOut");

        // Pull collateral from the caller (TrancheDepositor)
        SafeERC20.safeTransferFrom(IERC20(params.tokenIn), msg.sender, address(this), params.amountIn);

        // Approve NaraUSD contract to spend collateral
        SafeERC20.forceApprove(IERC20(params.tokenIn), naraUSD, params.amountIn);

        // Mint NaraUSD - mints to this adapter (msg.sender of mintWithCollateral)
        uint256 balanceBefore = IERC20(naraUSD).balanceOf(address(this));
        INaraUSD(naraUSD).mintWithCollateral(params.tokenIn, params.amountIn);
        uint256 minted = IERC20(naraUSD).balanceOf(address(this)) - balanceBefore;

        // Forward minted NaraUSD to the recipient (TrancheDepositor)
        SafeERC20.safeTransfer(IERC20(naraUSD), params.recipient, minted);

        return minted;
    }
}
