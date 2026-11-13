// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ICDOComponent } from "./ICDOComponent.sol";

interface IStrategy is ICDOComponent {

    function deposit (
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address owner
    ) external returns (uint256);
    function deposit (
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address owner,
        bytes memory options
    ) external returns (uint256);

    function withdraw (
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address sender,
        address receiver
    ) external returns (uint256);
    function withdraw (
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address sender,
        address receiver,
        bool shouldSkipCooldown
    ) external returns (uint256);
    function withdraw (
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address sender,
        address receiver,
        bool shouldSkipCooldown,
        bytes memory options
    ) external returns (uint256);

    function totalAssets () external view returns (uint256);
    function totalAssets (uint256 latestNav, uint256 timestamp) external view returns (uint256);
    function totalAssetsSnapshot(
        uint256 latestNav,
        uint256 timestamp
    )
        external
        view
        returns (
            uint256 navT1,
            uint256 navT1Time,
            uint256 navMTM,
            uint256 navMTMTime
        );

    function reduceReserve (address token, uint256 tokenAmount, address receiver) external;

    function convertToAssets (address token, uint256 tokenAmount, Math.Rounding rounding) external view returns (uint256 baseAssets);
    function convertToTokens (address token, uint256 baseAssets, Math.Rounding rounding) external view returns (uint256 tokenAmount);

    function getSupportedTokens () external view returns (IERC20[] memory);
    function ensureRedeemable(address caller, address metaToken, uint256 baseAssets) external view;


    function depositFeeBps(address tranche, address tokenIn, uint256 tokenAmount) external view returns (uint256 feeBps);
    /// @notice Returns an additional withdrawal fee in basis points.
    /// @dev Queried only when strategy options are nonempty and shares are not being locked.
    ///      Empty options use the default path without this additional fee.
    ///      Uses 10_000 = 100%, like depositFeeBps. Added to the CDO fee and subject to tranche retention;
    ///      this does not pay an underlying protocol fee.
    /// @param baseAssets Requested net assets for withdraw; gross assets before fees for redeem.
    ///      Amount-dependent policies must account for these different quote inputs.
    /// @return feeBps Additional fee in basis points (100 = 1%). Configuration must keep the combined exit fee below 100%.
    function withdrawalFeeBps(address tranche, address tokenOut, uint256 baseAssets, bytes memory options) external view returns (uint256 feeBps);

    function maxWithdraw(address tranche, address tokenIn, uint256 tokenAmount) external view returns (uint256 assets);
    function maxDeposit(address tranche, address tokenIn, uint256 tokenAmount) external view returns (uint256 assets);

    function supportsToken(address token) external view returns (bool);
    // Returns the protocol share token (e.g. mHYPER for Midas, spVault shares for Spark).
    function shareToken() external view returns (address);

    // Returns the exchange rate of 1 share in base asset terms, scaled to 1e18.
    // For MultiStrategy, it should return the senior sub-strategy rate.
    function getRate() external view returns (uint256);

    function configure () external;
}
