// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Math} from '@openzeppelin/contracts/utils/math/Math.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/ERC20.sol';
import {IERC4626} from '@openzeppelin/contracts/interfaces/IERC4626.sol';
import {IERC20Metadata} from '@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol';
import {SafeERC20} from '@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol';
import {IErrors} from '../../interfaces/IErrors.sol';
import {IStrataCDO} from '../../interfaces/IStrataCDO.sol';
import {IERC20Cooldown, IUnstakeCooldown} from '../../interfaces/cooldown/ICooldown.sol';
import {Strategy} from '../../Strategy.sol';

/**
 * @title ERC4626Strategy
 * @notice Holds ERC-4626 vault shares and supports deposits and withdrawals in shares or base assets.
 * @dev Base-asset deposits are valued using the shares actually received. Derived strategies
 *      must override depositFeeBps when the underlying vault charges a deposit fee.
 *      Share withdrawals use erc20Cooldown; base-asset withdrawals use unstakeCooldown
 *      and its configured vault-specific handler.
 *      Default ceil conversions assume OpenZeppelin's virtual-balance formula with one
 *      virtual asset and 10 ** (shareDecimals - assetDecimals) virtual shares.
 *      Override the conversion methods for vaults that use a different formula.
 */
abstract contract ERC4626Strategy is Strategy {
    IERC20Cooldown public erc20Cooldown;
    IUnstakeCooldown public unstakeCooldown;

    /** Configuration */

    uint256 public sharesCooldownJrt;
    uint256 public sharesCooldownSrt;

    struct TTokenConfig {
        bool jrtDepositsPaused;
        bool jrtWithdrawalsPaused;
        bool srtDepositsPaused;
        bool srtWithdrawalsPaused;
    }

    mapping(address token => TTokenConfig) public tokenConfigs;

    uint256[45] private __gap;

    /// @dev Virtual shares used by the default OpenZeppelin-compatible ceil conversions.
    uint256 private immutable VIRTUAL_SHARES;

    event CooldownsChanged(uint256 jrt, uint256 srt);
    event TokenConfigChanged(address token, TTokenConfig config);

    error TokenDepositPaused(address tranche, address token);
    error TokenWithdrawalPaused(address tranche, address token);

    constructor(IERC4626 vault) Strategy(vault.asset(), address(vault)) {

        require(shareTokenDecimals >= baseAssetDecimals, "ShareDecimalsBelowAssetDecimals");
        VIRTUAL_SHARES = 10 ** (shareTokenDecimals - baseAssetDecimals);
    }

    function ERC4626Strategy_init(
        address owner_,
        address acm_,
        IStrataCDO cdo_,
        IERC20Cooldown erc20Cooldown_,
        IUnstakeCooldown unstakeCooldown_
    ) internal onlyInitializing {
        AccessControlled_init(owner_, acm_);

        cdo = cdo_;
        erc20Cooldown = erc20Cooldown_;
        unstakeCooldown = unstakeCooldown_;

        SafeERC20.forceApprove(IERC20(_shareToken), address(erc20Cooldown), type(uint256).max);
        SafeERC20.forceApprove(IERC20(_shareToken), address(unstakeCooldown), type(uint256).max);
    }

    /**
     * @notice Processes deposits of base assets or vault shares for the CDO.
     * @dev Base assets are deposited into the vault and valued using convertToAssets on the
     *      shares received. Direct share deposits use the base-asset value supplied by the CDO.
     * @param tranche The tranche receiving the deposit
     * @param token The base asset or vault share token
     * @param tokenAmount The amount of tokens to deposit
     * @param baseAssets The base-asset value supplied for a direct share deposit
     * @param owner The account from which tokens are transferred
     * @return The base-asset value of the deposited shares
     */
    function deposit(
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address owner
    ) public override onlyCDO returns (uint256) {
        bool isDepositEnabled = isTokenEnabledForDeposit(tranche, token);
        if (!isDepositEnabled) {
            revert TokenDepositPaused(tranche, token);
        }
        SafeERC20.safeTransferFrom(IERC20(token), owner, address(this), tokenAmount);
        return depositToken(tranche, token, tokenAmount, baseAssets, owner);
    }

    /// @dev Called after the deposit pause check and token transfer to this strategy.
    ///      Overrides must process the tokens already received and must not transfer them
    ///      from owner again. The owner parameter identifies the original token owner.
    function depositToken(
        address , // tranche
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address // owner
    ) internal virtual returns (uint256) {
        if (token == baseAsset) {
            IERC4626 vault = IERC4626(_shareToken);
            SafeERC20.forceApprove(IERC20(baseAsset), address(vault), tokenAmount);

            uint sharesBefore = vault.balanceOf(address(this));
            vault.deposit(tokenAmount, address(this));
            uint256 sharesReceived = vault.balanceOf(address(this)) - sharesBefore;
            // Value the shares actually received after any deposit fee and rounding.
            uint256 baseAssetsNet = convertToAssets(_shareToken, sharesReceived, Math.Rounding.Floor);
            return baseAssetsNet;
        }
        if (token == _shareToken) {
            // Shares were transferred above.
            return baseAssets;
        }
        revert UnsupportedToken(token);
    }

    /**
     * @notice Processes withdrawals of vault shares or base assets for the CDO.
     * @dev Share withdrawals use the tranche's configured share cooldown. Base-asset
     *      withdrawals pass shares to the configured unstake handler, which may settle asynchronously.
     * @param tranche The tranche withdrawing assets
     * @param token The base asset or vault share token
     * @param tokenAmount Unused; the share amount is calculated from baseAssets
     * @param baseAssets The base-asset value to withdraw
     * @param receiver The account that will receive the withdrawal
     * @param sender The account that initiated the withdrawal
     * @return The shares transferred or the requested base-asset amount, depending on token
     */
    function withdraw(
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address sender,
        address receiver
    ) public override onlyCDO returns (uint256) {
        return withdrawInner(tranche, token, tokenAmount, baseAssets, sender, receiver, false);
    }

    function withdraw(
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address sender,
        address receiver,
        bool shouldSkipCooldown
    ) public override onlyCDO returns (uint256) {
        return withdrawInner(tranche, token, tokenAmount, baseAssets, sender, receiver, shouldSkipCooldown);
    }

    function withdrawInner(
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address sender,
        address receiver,
        bool shouldSkipCooldown
    ) internal returns (uint256) {
        bool isWithdrawalEnabled = isTokenEnabledForWithdrawal(tranche, token);
        if (!isWithdrawalEnabled) {
            revert TokenWithdrawalPaused(tranche, token);
        }
        return withdrawToken(tranche, token, tokenAmount, baseAssets, sender, receiver, shouldSkipCooldown);
    }

    function withdrawToken(
        address tranche,
        address token,
        uint256 /* tokenAmount */,
        uint256 baseAssets,
        address sender,
        address receiver,
        bool shouldSkipCooldown
    ) internal virtual returns (uint256) {

        // Round up the shares corresponding to the requested base-asset value.
        uint256 shares = convertToTokens(_shareToken, baseAssets, Math.Rounding.Ceil);
        if (token == _shareToken) {
            uint256 cooldownSeconds = shouldSkipCooldown
                ? 0
                : (cdo.isJrt(tranche) ? sharesCooldownJrt : sharesCooldownSrt);
            erc20Cooldown.transfer(IERC20(_shareToken), sender, receiver, shares, cooldownSeconds);
            return shares;
        }
        if (token == baseAsset) {
            unstakeCooldown.transfer(IERC20(_shareToken), sender, receiver, shares);
            return baseAssets;
        }
        revert UnsupportedToken(token);
    }

    /**
     * @notice Withdraws tokens from the strategy's reserve for the CDO.
     * @dev Share withdrawals bypass the share cooldown. Base-asset withdrawals convert
     *      to shares with floor rounding and use the configured unstake handler.
     * @param token The base asset or vault share token
     * @param tokenAmount The amount denominated in the requested token
     * @param receiver The account that will receive the withdrawal
     */
    function reduceReserve(address token, uint256 tokenAmount, address receiver) public virtual onlyCDO {
        if (token == _shareToken) {
            erc20Cooldown.transfer(IERC20(_shareToken), receiver, receiver, tokenAmount, 0);
            return;
        }
        if (token == baseAsset) {
            // Convert the requested base-asset amount to shares, rounding down.
            uint256 shares = convertToTokens(_shareToken, tokenAmount, Math.Rounding.Floor);
            if (shares == 0) {
                revert ZeroAmount();
            }
            unstakeCooldown.transfer(IERC20(_shareToken), receiver, receiver, shares);
            return;
        }
        revert UnsupportedToken(token);
    }

    /**
     * @notice Returns the current base-asset value of the vault shares held by the strategy.
     * @dev Uses the vault's convertToAssets without additional smoothing or fee adjustments.
     * @return baseAssets The base-asset value of the strategy's share balance
     */
    function totalAssets() public view virtual returns (uint256 baseAssets) {
        uint256 shares = IERC4626(_shareToken).balanceOf(address(this));
        baseAssets = IERC4626(_shareToken).convertToAssets(shares);
        return baseAssets;
    }

    /**
     * @notice Returns the current base-asset value of the strategy's vault shares.
     * @dev Ignores the time parameters and delegates to totalAssets().
     * @return baseAssets The base-asset value of the strategy's share balance
     */
    function totalAssets(uint256, uint256) public view virtual returns (uint256 baseAssets) {
        return totalAssets();
    }

    /**
     * @notice Converts supported tokens to their base-asset value.
     * @dev Base assets pass through unchanged. For shares, floor rounding uses the vault's
     *      convertToAssets; ceil rounding uses OpenZeppelin's virtual-balance formula.
     *      Preview methods are avoided because they may include fees.
     * @param token The base asset or vault share token
     * @param tokenAmount The amount of tokens to convert
     * @param rounding The rounding direction (floor or ceil)
     * @return The equivalent amount of base assets
     */
    function convertToAssets(
        address token,
        uint256 tokenAmount,
        Math.Rounding rounding
    ) public view virtual override returns (uint256) {
        if (token == _shareToken) {
            if (rounding == Math.Rounding.Floor) {
                return IERC4626(_shareToken).convertToAssets(tokenAmount);
            }
            // Apply the OpenZeppelin virtual-balance formula with ceil rounding, excluding fees.
            return
                Math.mulDiv(
                    tokenAmount,
                    IERC4626(_shareToken).totalAssets() + 1,
                    IERC4626(_shareToken).totalSupply() + VIRTUAL_SHARES,
                    Math.Rounding.Ceil
                );
        }
        if (token == baseAsset) {
            return tokenAmount;
        }
        revert UnsupportedToken(token);
    }

    /**
     * @notice Converts base assets to the equivalent amount of supported tokens.
     * @dev Base assets pass through unchanged. For shares, floor rounding uses the vault's
     *      convertToShares; ceil rounding uses OpenZeppelin's virtual-balance formula.
     *      Preview methods are avoided because they may include fees.
     * @param token The base asset or vault share token
     * @param baseAssets The amount of base assets to convert
     * @param rounding The rounding direction (floor or ceil)
     * @return The equivalent amount of the requested token
     */
    function convertToTokens(
        address token,
        uint256 baseAssets,
        Math.Rounding rounding
    ) public view virtual override returns (uint256) {
        if (token == _shareToken) {
            if (rounding == Math.Rounding.Floor) {
                return IERC4626(_shareToken).convertToShares(baseAssets);
            }
            // Apply the OpenZeppelin virtual-balance formula with ceil rounding, excluding fees.
            return
                Math.mulDiv(
                    baseAssets,
                    IERC4626(_shareToken).totalSupply() + VIRTUAL_SHARES,
                    IERC4626(_shareToken).totalAssets() + 1,
                    Math.Rounding.Ceil
                );
        }
        if (token == baseAsset) {
            return baseAssets;
        }
        revert UnsupportedToken(token);
    }

    /**
     * @notice Checks that the caller holds shares worth at least the specified base-asset amount.
     * @dev Checks share value rather than immediate withdrawal availability or vault limits.
     * @param caller The account whose share balance is checked
     * @param baseAssets The minimum base-asset value required
     */
    function ensureRedeemable(address caller, address /* token */, uint256 baseAssets) external view virtual {
        uint256 callerShares = IERC4626(_shareToken).balanceOf(caller);
        uint256 callerBaseAssets = IERC4626(_shareToken).convertToAssets(callerShares);
        require(callerBaseAssets >= baseAssets, 'MetaVaultExceededMaxWithdraw');
    }

    /**
     * @notice Returns the supported tokens: vault shares and the base asset.
     */
    function getSupportedTokens() external view virtual returns (IERC20[] memory) {
        IERC20[] memory tokens = new IERC20[](2);
        tokens[0] = IERC20(_shareToken);
        tokens[1] = IERC20(baseAsset);
        return tokens;
    }

    /**
     * @notice Checks if withdrawals are enabled for a specific token and tranche combination
     * @dev Does not validate if the token is supported by the strategy - caller must ensure token validity.
     *      Returns true if withdrawals are not paused for the given tranche type (JRT/SRT).
     * @param tranche The address of the tranche (JRT or SRT), or address(0) for a MultiStrategy rebalance
     * @param token The address of the token to check (not validated against supported tokens)
     * @return True if withdrawals are enabled (not paused), false otherwise
     */
    function isTokenEnabledForWithdrawal(address tranche, address token) public view returns (bool) {
        if (tranche == address(0)) {
            // MultiStrategy uses address(0) for internal rebalances, which bypass tranche-specific pauses.
            return true;
        }
        bool isWithdrawalPaused = cdo.isJrt(tranche)
            ? tokenConfigs[token].jrtWithdrawalsPaused
            : tokenConfigs[token].srtWithdrawalsPaused;
        return isWithdrawalPaused != true;
    }

    /**
     * @notice Checks if deposits are enabled for a specific token and tranche combination
     * @dev Does not validate if the token is supported by the strategy - caller must ensure token validity.
     *      Returns true if deposits are not paused for the given tranche type (JRT/SRT).
     * @param tranche The address of the tranche (JRT or SRT), or address(0) for a MultiStrategy rebalance
     * @param token The address of the token to check (not validated against supported tokens)
     * @return True if deposits are enabled (not paused), false otherwise
     */
    function isTokenEnabledForDeposit(address tranche, address token) public view returns (bool) {
        if (tranche == address(0)) {
            // MultiStrategy uses address(0) for internal rebalances, which bypass tranche-specific pauses.
            return true;
        }
        bool isDepositPaused = cdo.isJrt(tranche)
            ? tokenConfigs[token].jrtDepositsPaused
            : tokenConfigs[token].srtDepositsPaused;
        return isDepositPaused != true;
    }

    /**
     * @notice Sets the Junior and Senior cooldowns for direct vault-share withdrawals.
     * @dev Each cooldown is capped at seven days. Base-asset withdrawal timing is managed
     *      separately by the configured unstake handler and the underlying vault.
     */
    function setCooldowns(
        uint256 sharesCooldownJrt_,
        uint256 sharesCooldownSrt_
    ) external onlyRole(UPDATER_STRAT_CONFIG_ROLE) {
        uint256 WEEK = 7 days;
        if (sharesCooldownJrt_ > WEEK || sharesCooldownSrt_ > WEEK) {
            revert InvalidConfigCooldown();
        }
        sharesCooldownJrt = sharesCooldownJrt_;
        sharesCooldownSrt = sharesCooldownSrt_;

        bool isDisabled = sharesCooldownJrt_ == 0 && sharesCooldownSrt_ == 0;
        erc20Cooldown.setCooldownDisabled(IERC20(_shareToken), isDisabled);
        emit CooldownsChanged(sharesCooldownJrt_, sharesCooldownSrt_);
    }

    /**
     * @notice Updates the configuration for a supported token
     * @dev Controls whether deposits/withdrawals are paused for junior (jrt) and/or senior (srt) tranches.
     *      By default (false), all tokens and actions are allowed. Set to true to pause specific actions.
     *      Only callable by accounts with PAUSER_ROLE.
     * @param token The address of the token to configure (vault shares or base asset)
     * @param config The token configuration with pause flags
     */
    function setTokenConfig(address token, TTokenConfig calldata config) external onlyRole(PAUSER_ROLE) {
        if (supportsToken(token) == false) {
            revert UnsupportedToken(token);
        }
        tokenConfigs[token] = config;
        emit TokenConfigChanged(token, config);
    }

    function supportsToken(address token) public view virtual returns (bool) {
        return token == _shareToken || token == baseAsset;
    }
}
