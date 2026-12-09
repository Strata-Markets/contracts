// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IInsuranceVault } from "../symbiotic/interfaces/IInsuranceVault.sol";
import { IStrategy } from "./IStrategy.sol";
import {IAccounting} from "./IAccounting.sol";
import { ITranche } from "./ITranche.sol";
import { ISharesCooldown } from "./cooldown/ISharesCooldown.sol";

interface IStrataCDO {

    enum TExitMode {
        Dynamic,
        Fee,
        AssetsLock,
        SharesLock,
        ERC4626,
        CoverageBlocked
    }

    function baseAssetDecimals() external view returns (uint256);

    function insuranceVault() external view returns (IInsuranceVault);
    function accounting() external view returns (IAccounting);
    function strategy() external view returns (IStrategy);
    function sharesCooldown() external view returns (ISharesCooldown);

    function totalAssets (address tranche) external view returns (uint256);
    function totalAssetsSettled (address tranche) external view returns (uint256);
    function totalAssetsDepositable (address tranche) external view returns (uint256);
    function totalAssetsRedeemable (address tranche) external view returns (uint256);
    function totalStrategyAssets () external view returns (uint256);
    function totalStrategyAssets (uint256 latestNav, uint256 timestamp) external view returns (uint256);
    function totalStrategyAssetsSnapshot(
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

    function updateAccounting () external;
    function updateBalanceFlow () external;

    function deposit (address tranche, address token, uint256 tokenAmount, uint256 baseAssets, bytes memory strategyOptions) external;
    function withdraw (address tranche, address token, uint256 tokenAmount, uint256 baseAssets, address owner, address receiver, bytes memory strategyOptions) external;
    function cooldownShares(
        address tranche,
        address token,
        uint256 shares,
        address sender,
        address receiver,
        uint256 fee,
        uint32 cooldownSeconds,
        bytes memory strategyOptions
    ) external;

    /// @notice Stored tranche NAVs excluding shares held by SharesCooldown.
    function totalAssetsUnlocked() external view returns (uint256 jrtNav, uint256 srtNav);

    function maxWithdraw(address tranche) external view returns (uint256);
    function maxWithdraw(address tranche, address owner) external view returns (uint256);
    /// @notice Withdrawal limit in base assets for the requested token route.
    function maxWithdraw(address tranche, address owner, address token) external view returns (uint256);
    function maxWithdrawUnlocked(address tranche, address owner) external view returns (uint256);
    function maxWithdrawUnlocked(address tranche, address owner, address token) external view returns (uint256);
    function maxDeposit(address tranche) external view returns (uint256);
    /// @notice Deposit limit in base assets for the requested token route.
    function maxDeposit(address tranche, address token) external view returns (uint256);

    // reverts if neither Jrt nor Srt
    function isJrt (address tranche) external view returns (bool);

    function jrtVault() external view returns (ITranche);
    function srtVault() external view returns (ITranche);

    function accrueFee(address tranche, uint256 assetsFee) external;
    function exitFeeJrt () external view returns (uint256);
    function exitFeeSrt () external view returns (uint256);

    function calculateExitMode (address tranche, address owner) external view returns (TExitMode mode, uint256 feeBps, uint32 cooldownSeconds);
    function calculateExitMode (address tranche, address owner, uint256 assets) external view returns (TExitMode mode, uint256 feeBps, uint32 cooldownSeconds);

    function setActionStates (address tranche, bool isDepositEnabled, bool isWithdrawEnabled) external;
    function setValuationPrice (uint128 valuationPrice) external;
    function writeDownInsuranceClaim(uint256 maxPrincipalLoss) external returns (uint256 amount);
    function setUnderwriterFeeBps(uint256 fee) external;
}

interface IStrataCDOSetters {
    function setExitFees (uint256 feeJrt, uint256 feeSrt) external;
}
