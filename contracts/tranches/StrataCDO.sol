// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

/**
 ____  _             _          ____ ____   ___
/ ___|| |_ _ __ __ _| |_ __ _  / ___|  _ \ / _ \
\___ \| __| '__/ _` | __/ _` || |   | | | | | | |
 ___) | |_| | | (_| | || (_| || |___| |_| | |_| |
|____/ \__|_|  \__,_|\__\__,_| \____|____/ \___/
*/

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { AccessControlled } from "../governance/AccessControlled.sol";
import { IErrors } from "./interfaces/IErrors.sol";
import { ITranche } from "./interfaces/ITranche.sol";
import { IStrategy } from "./interfaces/IStrategy.sol";
import { IStrataCDO, IStrataCDOSetters } from "./interfaces/IStrataCDO.sol";
import { TActionState } from "./structs/TActionState.sol";
import { IAccounting } from "./interfaces/IAccounting.sol";
import { ISharesCooldown } from "./interfaces/cooldown/ISharesCooldown.sol";
import { IInsuranceMiddleware } from "./symbiotic/interfaces/IInsuranceMiddleware.sol";
import { IInsuranceVault } from "./symbiotic/interfaces/IInsuranceVault.sol";
import { IStrataAccounting } from "./symbiotic/interfaces/IStrataAccounting.sol";
import { RoundingGuard } from "./utils/RoundingGuard.sol";


/// @notice Core CDO contract that orchestrates Tranches, Accounting, and Strategy
/// @dev Manages deposits, withdrawals, and asset distribution between tranches
contract StrataCDO is IErrors, IStrataCDO, IStrataCDOSetters, AccessControlled {

    /// @dev Accounting contract for managing asset flows and TVL redistribution
    /// @notice This contract handles the calculation of asset distribution between tranches based on target APRs
    /// @dev It's responsible for updating tranche balances, calculating risk-adjusted returns, and maintaining the reserve
    IAccounting public accounting;

    /// @dev The underlying investment strategy contract for this CDO
    /// @notice This contract implements the specific investment logic, e.g., USDe staking
    /// @dev Responsible for handling deposits, withdrawals, and calculating total assets
    /// @dev Interacts directly with external protocol to generate returns
    IStrategy public strategy;

    /// @notice Junior (BB) Tranche
    ITranche public jrtVault;

    /// @notice Senior (AA) Tranche
    ITranche public srtVault;

    /// @dev Address of the treasury wallet
    /// @dev Used as the recipient when reducing reserves
    /// @dev Can be updated by the RESERVE_MANAGER_ROLE
    address public treasury;

    /// @dev Controls the ability to deposit into or withdraw from the junior tranche
    TActionState public actionsJrt;

    /// @dev Controls the ability to deposit into or withdraw from the senior tranche
    TActionState public actionsSrt;

    /// @dev Configurable minimum JRT price per share, below which the protocol automatically pauses deposits
    uint256 public jrtShortfallPausePrice;

    /// @dev Withdrawal fees for the Junior Tranche
    uint256 public exitFeeJrt;

    /// @dev Withdrawal fees for the Senior Tranche
    uint256 public exitFeeSrt;

    ISharesCooldown immutable public sharesCooldown;
    /// @dev Preserves the former sharesCooldown storage slot for proxy upgrades
    ISharesCooldown private sharesCooldown__;

    /// @dev The Symbiotic insurance middleware receiving underwriter fee payments
    IInsuranceMiddleware public insuranceMiddleware;

    /// @dev When true, accrued underwriter fee is sent to `underwriterFeeRewardSafe` for manual distribution in
    ///      Strata assets (via the Symbiotic UI). When false (default), it flows to the Symbiotic
    ///      AppAdapter for the automatic CoWSwap convert-to-vault-asset reward flow.
    bool public manualUnderwriterFeeDistribution;

    /// @dev Receiver of the underwriter fee when `manualUnderwriterFeeDistribution` is true (a dedicated safe).
    address public underwriterFeeRewardSafe;

    /// @dev Holds the swapped coverage assets backing `accounting.insuranceAmount` and pays a
    ///      redeeming Senior its covered slice. Never part of the strategy, so never part of nav.
    IInsuranceVault public insuranceVault;

    /// @dev Supports only base assets with <= 18 decimals.
    uint256 public immutable baseAssetDecimals;

    event DepositsStateChanged(address indexed tranche, bool enabled);
    event WithdrawalsStateChanged(address indexed tranche, bool enabled);
    event ReserveReduced(address token, uint256 amount);
    event ReserveDistributed(uint256 jrtAmount, uint256 srtAmount);
    event UnderwriterFeePaid(address token, uint256 tokenAmount, uint256 baseAssets);
    event InsuranceConfigSet(address insuranceMiddleware, address insuranceVault);
    event ManualUnderwriterFeeDistributionSet(bool enabled);
    event UnderwriterFeeRewardSafeSet(address safe);
    event UnderwriterFeePercentageChanged(uint256 fee);
    event InsuranceClaimFunded(address token, uint256 amount, uint256 baseAssets);
    event TreasurySet(address treasury);
    event JrtShortfallPausePriceSet(uint256 pricePerShare);
    event ExitFeesSet(uint256 jrt, uint256 srt);

    error Shortfall(uint256 jrtPrice);


    /// @notice Restricts function access to only the junior (JRT) or senior (SRT) tranche contracts
    modifier onlyTranche() {
        if (msg.sender != address(jrtVault) && msg.sender != address(srtVault)) {
            revert InvalidCaller(msg.sender);
        }
        _;
    }

    constructor (IERC20Metadata baseAsset, ISharesCooldown sharesCooldown_) {
        baseAssetDecimals = baseAsset.decimals();
        sharesCooldown = sharesCooldown_;
    }

    function initialize(
        address owner_,
        address acm_
    ) public virtual initializer {
        AccessControlled_init(owner_, acm_);
        jrtShortfallPausePrice = 0.01e18;
    }

    /// @notice Calculates the total assets for a specific tranche
    /// @dev Retrieves the overall TVL from the strategy and determines the asset split
    /// @param tranche The address of the tranche (junior or senior) to return assets for
    /// @return The total assets allocated to the specified tranche
    /// @dev This function:
    ///      1. Gets the total TVL from the strategy
    ///      2. Uses the accounting contract to calculate the asset split
    ///      3. Returns the assets allocated to the specified tranche
    function totalAssets(address tranche) public view returns (uint256) {
        (uint256 jrtAssets, uint256 srtAssets, ) = accounting.totalAssets();
        if (isJrt(tranche)) {
            return jrtAssets;
        }
        return srtAssets;
    }

    /// @notice Calculates the settled total assets for a specific tranche
    /// @dev Uses accounting's settled asset split when supported.
    /// @param tranche The address of the tranche (junior or senior) to return settled assets for
    /// @return The settled total assets allocated to the specified tranche
    function totalAssetsSettled(address tranche) public view returns (uint256) {
        (uint256 jrtAssets, uint256 srtAssets, ) = accounting.totalAssetsSettled();
        if (isJrt(tranche)) {
            return jrtAssets;
        }
        return srtAssets;
    }

    /// @dev Returns the depositable NAV: max(MtM price, epoch price), regardless of the Tranche configuration.
    ///      The caller chooses whether to use totalAssetsDepositable(), totalAssetsSettled(), or totalAssets().
    function totalAssetsDepositable(address tranche) public view returns (uint256) {
        (
            uint256 jrtNavLive,
            uint256 srtNavLive,
            uint256 jrtNavSettled,
            uint256 srtNavSettled
        ) = accounting.totalAssetsLiveAndSettled();
        return isJrt(tranche)
            ? Math.max(jrtNavLive, jrtNavSettled)
            : Math.max(srtNavLive, srtNavSettled);
    }

    /// @dev Returns the redeemable NAV: min(MtM price, epoch price), regardless of the Tranche configuration.
    ///      The caller chooses whether to use totalAssetsRedeemable(), totalAssetsSettled(), or totalAssets().
    function totalAssetsRedeemable(address tranche) public view returns (uint256) {
        (
            uint256 jrtNavLive,
            uint256 srtNavLive,
            uint256 jrtNavSettled,
            uint256 srtNavSettled
        ) = accounting.totalAssetsLiveAndSettled();
        return isJrt(tranche)
            ? Math.min(jrtNavLive, jrtNavSettled)
            : Math.min(srtNavLive, srtNavSettled);
    }

    /// @notice Returns the current total assets held in the strategy
    /// @dev This method retrieves the fresh amount of assets directly from the strategy contract
    /// @return uint256 The current total assets in the strategy
    function totalStrategyAssets() public view returns (uint256) {
        return strategy.totalAssets();
    }

    function totalStrategyAssets(uint256 latestNav, uint256 timestamp) public view returns (uint256) {
        return strategy.totalAssets(latestNav, timestamp);
    }

    function totalStrategyAssetsSnapshot(
        uint256 latestNav,
        uint256 timestamp
    ) external view returns (
        uint256 navT1,
        uint256 navT1Time,
        uint256 navMTM,
        uint256 navMTMTime
    ) {
        return strategy.totalAssetsSnapshot(latestNav, timestamp);
    }

    function pricePerShare(address tranche) public view returns (uint256) {
        uint256 assets = totalAssets(tranche);
        uint256 supply = ITranche(tranche).totalSupply();
        return calculatePricePerShare(assets, supply, baseAssetDecimals);
    }

    function pricePerShareSettled(address tranche) public view returns (uint256) {
        uint256 assets = totalAssetsSettled(tranche);
        uint256 supply = ITranche(tranche).totalSupply();
        return calculatePricePerShare(assets, supply, baseAssetDecimals);
    }

    function maxDeposit(address tranche) public view returns (uint256) {
        bool isJrt_ = isJrt(tranche);
        bool isDepositEnabled = isJrt_ ? actionsJrt.isDepositEnabled : actionsSrt.isDepositEnabled;
        if (isDepositEnabled == false) {
            return 0;
        }
        return accounting.maxDeposit(isJrt_);
    }

    /// @notice Returns the deposit limit in base assets for the requested token route.
    function maxDeposit(address tranche, address token) external view returns (uint256) {
        return Math.min(maxDeposit(tranche), strategy.maxDeposit(tranche, token, 0));
    }
    function maxWithdraw(address tranche) external view returns (uint256) {
        return maxWithdraw(tranche, address(0));
    }

    function maxWithdraw(address tranche, address owner) public view returns (uint256) {
        bool isJrt_ = isJrt(tranche);
        bool isWithdrawEnabled = isJrt_ ? actionsJrt.isWithdrawEnabled : actionsSrt.isWithdrawEnabled;
        if (isWithdrawEnabled == false) {
            return 0;
        }
        bool ownerIsSharesCooldown = owner != address(0) && owner == address(sharesCooldown);
        return accounting.maxWithdraw(isJrt_, ownerIsSharesCooldown);
    }

    /// @notice Returns the withdrawal limit in base assets for the requested token route.
    /// @dev Conservatively caps the whole exit by strategy capacity, without adding insurance coverage.
    function maxWithdraw(address tranche, address owner, address token) external view returns (uint256) {
        return Math.min(maxWithdraw(tranche, owner), strategy.maxWithdraw(tranche, token, 0));
    }

    /// @notice Public quote limit excluding pending Junior share locks, in base assets.
    /// @dev Assumes Senior shares are not locked. Execution retains the accounting limit in maxWithdraw.
    function maxWithdrawUnlocked(address tranche, address owner) public view returns (uint256) {
        uint256 max = maxWithdraw(tranche, owner);
        if (max == 0) {
            return 0;
        }
        if (isJrt(tranche) && owner != address(sharesCooldown)) {
            if (address(sharesCooldown) == address(0)) {
                return max;
            }
            (uint256 jrtNav, uint256 srtNav) = _totalAssetsConservative();
            jrtNav = Math.saturatingSub(jrtNav, _lockedSharesValue(jrtVault, jrtNav));
            // Configured ratios have at most three decimal places; round required backing up.
            uint256 minimumJunior = Math.mulDiv(srtNav, accounting.minimumJrtSrtRatio(), 1e18, Math.Rounding.Ceil);
            uint256 maxUnlocked = Math.saturatingSub(jrtNav, minimumJunior);
            return Math.min(max, maxUnlocked);
        }

        return max;
    }

    /// @notice Unlocked quote limit further capped by the selected strategy route.
    function maxWithdrawUnlocked(address tranche, address owner, address token) external view returns (uint256) {
        return Math.min(maxWithdrawUnlocked(tranche, owner), strategy.maxWithdraw(tranche, token, 0));
    }

    /// @dev Public maximum quotes use lower Junior backing and higher Senior obligations.
    function _totalAssetsConservative() internal view returns (uint256 jrtNav, uint256 srtNav) {
        (
            uint256 jrtNavLive,
            uint256 srtNavLive,
            uint256 jrtNavSettled,
            uint256 srtNavSettled
        ) = accounting.totalAssetsLiveAndSettled();
        return (Math.min(jrtNavLive, jrtNavSettled), Math.max(srtNavLive, srtNavSettled));
    }

    /// @notice Determines the exit mode and associated parameters for a withdrawal from a specific tranche.
    /// @dev Checks if shares cooldown is configured and calculates exit parameters based on coverage ratio.
    ///      If the owner is the shares cooldown contract, returns ERC4626 mode with no fees.
    ///      Junior lock requests below the unlocked floor return CoverageBlocked; other requests return SharesLock or Fee.
    /// @param tranche The address of the tranche (junior or senior).
    /// @param owner The shares owner. No fee or cooldown is applied when the shares cooldown contract redeems.
    /// @return mode The exit mode (ERC4626, SharesLock, Fee, or CoverageBlocked).
    /// @return fee The exit fee in 18 decimals (0 if no fee applies).
    /// @return cooldownSeconds The cooldown period in seconds (0 if no cooldown applies).
    function calculateExitMode (address tranche, address owner) external view returns (TExitMode mode, uint256 fee, uint32 cooldownSeconds) {
        return calculateExitMode(tranche, owner, 0);
    }

    function calculateExitMode (address tranche, address owner, uint256 baseAssetsOut) public view returns (TExitMode mode, uint256 fee, uint32 cooldownSeconds) {
        bool isJrt_ = isJrt(tranche);
        if (address(sharesCooldown) != address(0)) {
            if (owner == address(sharesCooldown)) {
                return (TExitMode.ERC4626, 0, 0);
            }
            uint32 cov = coverage(
                0,
                isJrt_ ? baseAssetsOut : 0,
                0,
                !isJrt_ ? baseAssetsOut : 0
            );
            ISharesCooldown.TExitParams memory exit = sharesCooldown.calculateExitParams(tranche, cov);
            if (exit.feePpm > 0) {
                // Convert to 18 decimals
                fee = uint256(exit.feePpm) * 1e18 / 1e6;
            }
            if (exit.sharesLock > 0) {
                // Reuse request-adjusted coverage, rounded down to ppm and scaled to Accounting's precision.
                // Configuration must keep the lowest Junior band locked and its threshold above the floor.
                if (isJrt_ && baseAssetsOut > 0) {
                    if (accounting.minimumJrtSrtRatio() > uint256(cov) * 1e12) {
                        return (TExitMode.CoverageBlocked, 0, 0);
                    }
                }
                return (TExitMode.SharesLock, fee, exit.sharesLock);
            }
        }
        if (fee == 0) {
            // default
            fee = isJrt_ ? exitFeeJrt : exitFeeSrt;
        }
        return (TExitMode.Fee, fee, 0);
    }

    /// @notice On behalf of a tranche, moves accrued fees from the tranche's TVL to the reserve.
    /// @param tranche The address of the tranche (JRT or SRT).
    /// @param assets The amount of fees to accrue.
    function accrueFee (address tranche, uint256 assets) external onlyTranche {
        accounting.accrueFee(isJrt(tranche), assets);
    }

    /// @notice Returns tranche NAVs excluding assets locked in the shares cooldown (silo).
    /// @dev Reads accounting totals and subtracts locked assets to compute available TVLs and coverage.
    function totalAssetsUnlocked() public view returns (uint256 jrtNav, uint256 srtNav) {
        // Include stored Junior losses and use the same effective NAV for totals and locked shares.
        (jrtNav, srtNav, ) = accounting.totalAssetsCoverageT0();

        // Value silo shares pro rata without fetching a different live NAV.
        uint256 jrtNavLocked = _lockedSharesValue(jrtVault, jrtNav);
        uint256 srtNavLocked = _lockedSharesValue(srtVault, srtNav);

        jrtNav = jrtNav > jrtNavLocked ? jrtNav - jrtNavLocked : 0;
        srtNav = srtNav > srtNavLocked ? srtNav - srtNavLocked : 0;
        return (jrtNav, srtNav);
    }

    function _lockedSharesValue(ITranche vault, uint256 trancheNav) internal view returns (uint256) {
        uint256 lockedShares = vault.balanceOf(address(sharesCooldown));
        if (lockedShares == 0) {
            return 0;
        }
        uint256 supply = vault.totalSupply();
        if (supply == 0) {
            return 0;
        }
        return Math.mulDiv(trancheNav, lockedShares, supply);
    }

    /// @notice Returns the coverage ratio using available TVLs (assets not locked in the silo).
    /// @dev Uses totals from totalAssetsUnlocked() so locked assets do not affect coverage.
    function coverage () public view returns (uint32) {
        return coverage(0, 0, 0, 0);
    }

    function coverage (
        uint256 jrtAssetsIn,
        uint256 jrtAssetsOut,
        uint256 srtAssetsIn,
        uint256 srtAssetsOut
    ) internal view returns (uint32) {
        (uint256 jrtNav, uint256 srtNav) = totalAssetsUnlocked();
        jrtNav = Math.saturatingSub(jrtNav + jrtAssetsIn, jrtAssetsOut);
        srtNav = Math.saturatingSub(srtNav + srtAssetsIn, srtAssetsOut);
        if (srtNav == 0) {
            return type(uint32).max;
        }
        uint256 coverage_ = jrtNav * 1e6 / srtNav;
        return coverage_ > type(uint32).max ? type(uint32).max : uint32(coverage_);
    }


    /// @notice Refreshes accounting state before tranche deposit or redemption flows.
    /// @dev Called by tranche contracts to sync balances with current strategy TVL.
    function updateAccounting () external onlyTranche {
        accounting.updateAccounting();
    }

    function deposit(address tranche, address token, uint256 tokenAmount, uint256 baseAssets, bytes memory strategyOptions) external onlyTranche nonReentrant {
        bool isJrt_ = isJrt(tranche);
        bool enabled = isJrt_ ? actionsJrt.isDepositEnabled : actionsSrt.isDepositEnabled;
        if (!enabled) {
            revert DepositsDisabled(tranche);
        }
        if (baseAssets > strategy.maxDeposit(tranche, token, tokenAmount)) {
            revert DepositRejectedByStrategy(tranche, token);
        }
        if (baseAssets > accounting.maxDeposit(isJrt_)) {
            revert DepositCapReached(tranche);
        }
        if (tokenAmount == 0 || baseAssets == 0) {
            revert ZeroAmount();
        }
        uint256 baseAssetsNet = strategyOptions.length == 0
            ? strategy.deposit(tranche, token, tokenAmount, baseAssets, /* owner: */ tranche)
            : strategy.deposit(tranche, token, tokenAmount, baseAssets, /* owner: */ tranche, strategyOptions);

        // The strategy converts deposited assets to shares and back to assets (assets -> shares -> assets).
        // This double conversion can introduce minor rounding discrepancies even when the strategy charges no fees.
        // To prevent artificial loss from rounding errors in fee-free scenarios, we use the original deposit amount
        // if the calculated amount differs by at most 1 wei.
        baseAssetsNet = RoundingGuard.preferOriginalWithin1Wei(baseAssets, baseAssetsNet);

        uint256 jrtAssetsIn = isJrt_ ? baseAssetsNet : 0;
        uint256 srtAssetsIn = isJrt_ ? 0             : baseAssetsNet;
        accounting.updateBalanceFlow(jrtAssetsIn, 0, srtAssetsIn, 0);
        shortfallCheck(isJrt_, true);
    }

    function withdraw(address tranche, address token, uint256 tokenAmount, uint256 baseAssets, address sender, address receiver, bytes memory strategyOptions) external onlyTranche nonReentrant {
        if (tokenAmount == 0 || baseAssets == 0) {
            revert ZeroAmount();
        }
        bool isJrt_ = isJrt(tranche);
        bool enabled = isJrt_ ? actionsJrt.isWithdrawEnabled : actionsSrt.isWithdrawEnabled;
        if (!enabled) {
            revert WithdrawalsDisabled(tranche);
        }
        bool isSharesLockup = sender == address(sharesCooldown);
        if (baseAssets > accounting.maxWithdraw(isJrt_, isSharesLockup)) {
            revert WithdrawalCapReached(tranche);
        }
        // When the sender is the shares lockup contract, we should skip any cooldown on our side,
        // unless the underlying protocol has some cooldown/unstake process.
        bool shouldSkipCooldown = isSharesLockup == true;

        // Book the flow first: it reports how much of this Senior exit is backed by the coverage
        // claim rather than the strategy, and clears that slice from insuranceAmount.
        uint256 jrtAssetsOut = isJrt_ ? baseAssets : 0;
        uint256 srtAssetsOut = isJrt_ ? 0          : baseAssets;
        uint256 insuranceBaseOut = accounting.updateBalanceFlow(0, jrtAssetsOut, 0, srtAssetsOut);

        // The covered slice is paid from the vault in the coverage token; only the remainder comes
        // out of the strategy. payCoverage reverts while the claim is unfunded, so the keeper must
        // finalize the Symbiotic claim before Senior redemptions can clear.
        uint256 baseAssetsFromStrategy = baseAssets - insuranceBaseOut;
        if (insuranceBaseOut > 0) {
            if (address(insuranceVault) == address(0)) {
                revert ZeroAddress();
            }
            // Revert here if funds are not yet in the insurance fund
            insuranceVault.payCoverage(_baseToCoverage(insuranceBaseOut), receiver);
            // Quote only the strategy remainder; insurance pays the covered portion separately.
            tokenAmount = strategy.convertToTokens(token, baseAssetsFromStrategy, Math.Rounding.Floor);
        }

        if (baseAssetsFromStrategy > 0) {
            // Insurance pays separately; check the strategy limit against its re-quoted remainder.
            if (baseAssetsFromStrategy > strategy.maxWithdraw(tranche, token, tokenAmount)) {
                revert WithdrawalRejectedByStrategy(tranche, token);
            }
            if (strategyOptions.length == 0) {
                strategy.withdraw(tranche, token, tokenAmount, baseAssetsFromStrategy, sender, receiver, shouldSkipCooldown);
            } else {
                strategy.withdraw(tranche, token, tokenAmount, baseAssetsFromStrategy, sender, receiver, shouldSkipCooldown, strategyOptions);
            }
        }
        shortfallCheck(isJrt_, false);
    }

    /// @notice Lets a tranche refresh APRs after NAV-affecting events (e.g., fee accrual in burnSharesAsFee).
    /// @dev updates use current NAVs as a zero flow delta.
    function updateBalanceFlow() external onlyTranche {
        accounting.updateBalanceFlow(0, 0, 0, 0);
    }

    /// @notice Initiates a cooldown period for share redemption by transferring shares to the cooldown contract.
    /// @dev Validates withdrawal permissions and delegates to the sharesCooldown contract to handle the lock-up.
    ///      The shares are held in escrow during the cooldown period before they can be redeemed for assets.
    ///      The caller MUST transfer the required shares to the shares cooldown contract before calling this function.
    /// @param tranche The address of the tranche (junior or senior).
    /// @param token The output asset selected by the user for redemption.
    /// @param shares The amount of shares to lock for cooldown.
    /// @param sender The address initiating the cooldown (original share owner).
    /// @param receiver The address that will receive the assets after cooldown completes.
    /// @param fee The exit fee to be applied when redeeming (in 18 decimals).
    /// @param cooldownSeconds The duration of the cooldown period in seconds.
    /// @param strategyOptions Strategy-specific encoded options for the redemption process.
    function cooldownShares(
        address tranche,
        address token,
        uint256 shares,
        address sender,
        address receiver,
        uint256 fee,
        uint32 cooldownSeconds,
        bytes memory strategyOptions
    ) external onlyTranche nonReentrant {
        if (shares == 0) {
            revert ZeroAmount();
        }
        bool isJrt_ = isJrt(tranche);
        bool enabled = isJrt_ ? actionsJrt.isWithdrawEnabled : actionsSrt.isWithdrawEnabled;
        if (!enabled) {
            revert WithdrawalsDisabled(tranche);
        }
        sharesCooldown.requestRedeem(ITranche(tranche), token, sender, receiver, shares, fee, cooldownSeconds, strategyOptions);
    }

    /// @notice Determines if the given address is the Junior (BB) Tranche
    /// @dev Used to differentiate between Junior and Senior Tranches
    /// @param tranche The address to check
    /// @return bool True if the address is the Junior Tranche, false if it's the Senior Tranche
    /// @dev Reverts with InvalidTranche error if the address is neither Junior nor Senior Tranche
    function isJrt (address tranche) public view returns (bool) {
        if (tranche == address(jrtVault)) {
            return true;
        }
        if (tranche == address(srtVault)) {
            return false;
        }
        revert InvalidTranche(tranche);
    }

    /// @notice Configures the CDO with its components
    /// @dev Can only be called once by the owner after components deployment
    function configure (
        IAccounting accounting_,
        IStrategy strategy_,
        ITranche jrtVault_,
        ITranche srtVault_
    ) external onlyOwner {
        if (address(accounting) != address(0)) {
            revert AlreadyConfigured();
        }
        require(address(this) == accounting_.getCDOAddress(), "A1");
        require(address(this) ==   strategy_.getCDOAddress(), "A2");
        require(address(this) ==   jrtVault_.getCDOAddress(), "A3");
        require(address(this) ==   srtVault_.getCDOAddress(), "A4");

        accounting = accounting_;
        strategy = strategy_;
        jrtVault = jrtVault_;
        srtVault = srtVault_;

        strategy_.configure();
        jrtVault_.configure();
        srtVault_.configure();
    }

    /// @notice Reduces the reserve and transfers tokens to the treasury
    /// @dev Only callable by RESERVE_MANAGER_ROLE
    function reduceReserve (address token, uint256 tokenAmount) external onlyRole(RESERVE_MANAGER_ROLE) {
        if (treasury == address(0)) {
            revert ZeroAddress();
        }
        // Reverts if the token is not supported
        uint256 baseAssets = strategy.convertToAssets(token, tokenAmount, Math.Rounding.Floor);
        // Reverts if not enough reserve
        accounting.reduceReserve(baseAssets, 0, 0);
        // Transfers tokens out instantly if possible, or through the cooldown process
        strategy.reduceReserve(token, tokenAmount, treasury);
        emit ReserveReduced(token, tokenAmount);
    }

    /// @notice Reduces the reserve by distributing assets to the tranches
    /// @dev Only callable by RESERVE_MANAGER_ROLE
    function distributeReserve (uint256 jrtAmountIn, uint256 srtAmountIn) external onlyRole(RESERVE_MANAGER_ROLE) {
        // The accounting contract reverts if reserves are insufficient.
        accounting.reduceReserve(jrtAmountIn + srtAmountIn, jrtAmountIn, srtAmountIn);
        emit ReserveDistributed(jrtAmountIn, srtAmountIn);
    }

    /// @notice Pays the accrued underwriter fee to the Symbiotic underwriters
    /// @dev Only callable by RESERVE_MANAGER_ROLE. Books the outflow against the underwriter fee bucket,
    ///      then transfers the tokens from the strategy to the receiver chosen by
    ///      `manualUnderwriterFeeDistribution`: the AppAdapter (automatic CoWSwap convert flow, default) or
    ///      `underwriterFeeRewardSafe` (manual distribution in Strata assets via the Symbiotic UI). A plain
    ///      transfer to the AppAdapter is equivalent to AppAdapter.reward(), which only pulls tokens.
    /// @param token The token to pay the underwriter fee in
    function payUnderwriterFee (address token) external onlyRole(RESERVE_MANAGER_ROLE) {
        address receiver = _underwriterFeeReceiver();
        accounting.updateAccounting();
        // Pay only fees backed by settled strategy assets; the unpaid remainder stays in the bucket.
        uint256 baseAssets = Math.min(accounting.totalUnderwriterFeeNav(), accounting.nav());
        if (baseAssets == 0) {
            revert ZeroAmount();
        }
        // Reverts if the token is not supported. Convert to tokens and back so the booked
        // reduction matches the transferred amount exactly; rounding dust stays in the bucket.
        uint256 tokenAmount = strategy.convertToTokens(token, baseAssets, Math.Rounding.Floor);
        uint256 baseAssetsNet = strategy.convertToAssets(token, tokenAmount, Math.Rounding.Floor);
        accounting.reduceUnderwriterFee(baseAssetsNet);
        // Transfers tokens out instantly if possible, or through the cooldown process
        strategy.reduceReserve(token, tokenAmount, receiver);
        emit UnderwriterFeePaid(token, tokenAmount, baseAssetsNet);
    }

    /// @notice Resolves the underwriter fee receiver from `manualUnderwriterFeeDistribution`.
    /// @dev Manual mode routes to the dedicated safe; automatic mode to the Symbiotic AppAdapter
    ///      (resolved via the insurance middleware). Reverts if the selected target is unset.
    function _underwriterFeeReceiver () internal view returns (address) {
        if (manualUnderwriterFeeDistribution) {
            if (underwriterFeeRewardSafe == address(0)) {
                revert ZeroAddress();
            }
            return underwriterFeeRewardSafe;
        }
        if (address(insuranceMiddleware) == address(0)) {
            revert ZeroAddress();
        }
        address appAdapter = address(insuranceMiddleware.appAdapter());
        if (appAdapter == address(0)) {
            revert ZeroAddress();
        }
        return appAdapter;
    }

    /// @notice Finalizes a Symbiotic claim: funds the insurance vault with the swapped proceeds.
    /// @dev Only callable by RESERVE_MANAGER_ROLE, the multisig that holds the slashed uniBTC and
    ///      swaps it. The proceeds deliberately never enter the strategy: on a loss the underlying is
    ///      usually the impaired asset, so buying back into it would expose Senior to a further drop.
    ///      The outstanding `insuranceAmount` is therefore left open and settles by paying redeeming
    ///      Seniors their covered slice from the vault. The caller MUST approve this contract for
    ///      `amount` of `token` beforehand. Each funding call finalizes the entire pending slash batch;
    ///      the operator must account for all its proceeds, including swap losses, before funding.
    /// @param token The coverage token the uniBTC was swapped into (e.g. USDC).
    /// @param amount The funded amount, in `token` units.
    function fundInsuranceClaim (address token, uint256 amount) external onlyRole(RESERVE_MANAGER_ROLE) nonReentrant {
        if (amount == 0) {
            revert ZeroAmount();
        }
        if (address(insuranceMiddleware) == address(0) || address(insuranceVault) == address(0)) {
            revert ZeroAddress();
        }
        // Straight from the multisig into the vault, so only this contract needs an approval.
        SafeERC20.safeTransferFrom(IERC20(token), msg.sender, address(insuranceVault), amount);
        insuranceVault.recordFunding(token, amount);
        // Report funded value in base assets; confirmation clears the entire pending collateral batch.
        uint256 baseAssets = _coverageToBase(amount);
        insuranceMiddleware.confirmInsuranceClaimFunding(address(this), baseAssets);
        emit InsuranceClaimFunded(token, amount, baseAssets);
    }

    /// @notice Absorbs an unrecoverable insurance funding shortfall with accrued fees, then Senior principal.
    /// @dev Checkpoints accounting and sizes the loss using current vault funding and valuation credit.
    ///      The operator must finalize available slash proceeds and confirm that further funding is unavailable.
    /// @param maxPrincipalLoss Maximum accepted Senior principal loss, excluding fee losses and valuation-credit unwind.
    /// @return amount Principal loss recognized; zero if no principal loss is needed.
    function writeDownInsuranceClaim(uint256 maxPrincipalLoss) external onlyRole(RESERVE_MANAGER_ROLE) nonReentrant returns (uint256 amount) {
        if (address(insuranceVault) == address(0)) {
            revert ZeroAddress();
        }
        accounting.updateAccounting();
        return accounting.writeDownInsuranceClaim(_coverageToBase(insuranceVault.fundedCoverage()), maxPrincipalLoss);
    }

    /// @notice Converts a base-asset amount into coverage-token units at the current valuation price.
    /// @dev The claim is denominated in base assets, the vault holds a stablecoin: a base token is
    ///      worth `valuationPrice` of it, so a de-pegged claim needs proportionally less coverage.
    function _baseToCoverage (uint256 baseAmount) internal view returns (uint256) {
        uint256 usd = Math.mulDiv(baseAmount, accounting.valuationPrice(), 1e18);
        return Math.mulDiv(usd, 10 ** insuranceVault.coverageTokenDecimals(), 10 ** baseAssetDecimals);
    }

    /// @notice Inverse of {_baseToCoverage}.
    function _coverageToBase (uint256 coverageAmount) internal view returns (uint256) {
        uint256 usd = Math.mulDiv(
            coverageAmount,
            10 ** baseAssetDecimals,
            10 ** insuranceVault.coverageTokenDecimals()
        );
        return Math.mulDiv(usd, 1e18, accounting.valuationPrice());
    }

    /// @notice Sets the Symbiotic insurance middleware and the vault backing `accounting.insuranceAmount`.
    function setInsuranceConfig (
        IInsuranceMiddleware insuranceMiddleware_,
        IInsuranceVault insuranceVault_
    ) external onlyOwner {
        // Stop future fees before disconnecting coverage; checkpoint using the old configuration.
        // Already accrued underwriter fees remain booked.
        if (address(insuranceMiddleware_) == address(0) && accounting.underwriterFeeBps() != 0) {
            accounting.setUnderwriterFeeBps(0);
            emit UnderwriterFeePercentageChanged(0);
        }
        // Checkpoint through the old pool while the CDO still exposes the old vault and middleware.
        accounting.setInsurancePool(insuranceMiddleware_);
        require(
            IStrataAccounting(address(accounting)).insuranceAmount() == 0 &&
            (address(insuranceVault) == address(0) || insuranceVault.fundedCoverage() == 0),
            "OpenInsuranceObligations"
        );
        insuranceMiddleware = insuranceMiddleware_;
        insuranceVault = insuranceVault_;
        emit InsuranceConfigSet(address(insuranceMiddleware_), address(insuranceVault_));
    }

    /// @notice Toggles underwriter fee routing between the AppAdapter (automatic) and the reward safe (manual)
    /// @param enabled True routes underwriter fee to `underwriterFeeRewardSafe`; false to the Symbiotic AppAdapter
    function setManualUnderwriterFeeDistribution (bool enabled) external onlyOwner {
        manualUnderwriterFeeDistribution = enabled;
        emit ManualUnderwriterFeeDistributionSet(enabled);
    }

    /// @notice Sets the dedicated safe that receives the underwriter fee in manual distribution mode
    function setUnderwriterFeeRewardSafe (address safe) external onlyOwner {
        underwriterFeeRewardSafe = safe;
        emit UnderwriterFeeRewardSafeSet(safe);
    }

    function setUnderwriterFeeBps (uint256 fee) external {
        if (address(insuranceMiddleware) != msg.sender) {
            revert InvalidCaller(msg.sender);
        }
        accounting.setUnderwriterFeeBps(fee);
        emit UnderwriterFeePercentageChanged(fee);
    }

    /// @notice Sets the address of the reserve treasury
    function setReserveTreasury (address treasury_) external onlyRole(RESERVE_MANAGER_ROLE) {
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    /// @notice Sets action states for the tranche; zero address affects both tranches
    function setActionStates (address tranche, bool isDepositEnabled, bool isWithdrawEnabled) external onlyRole(PAUSER_ROLE) {
        if (address(tranche) == address(0)) {
            setActionStatesInner(address(jrtVault), isDepositEnabled, isWithdrawEnabled);
            setActionStatesInner(address(srtVault), isDepositEnabled, isWithdrawEnabled);
            return;
        }
        setActionStatesInner(tranche, isDepositEnabled, isWithdrawEnabled);
    }

    /// @notice Internal function to set deposit and withdrawal states for a tranche
    function setActionStatesInner (address tranche, bool isDepositEnabled, bool isWithdrawEnabled) internal {
        TActionState storage state = isJrt(tranche)? actionsJrt : actionsSrt;
        if (state.isDepositEnabled != isDepositEnabled) {
            state.isDepositEnabled = isDepositEnabled;
            emit DepositsStateChanged(tranche, isDepositEnabled);
        }
        if (state.isWithdrawEnabled != isWithdrawEnabled) {
            state.isWithdrawEnabled = isWithdrawEnabled;
            emit WithdrawalsStateChanged(tranche, isWithdrawEnabled);
        }
    }

    /// @notice Sets the exit fees for the junior and senior tranches.
    /// @dev This method is only callable by the TwoStepConfigManager. Please see {twoStepConfigManager} for more details.
    function setExitFees (uint256 feeJrt, uint256 feeSrt) external onlyTwoStepConfigManager {
        require(feeJrt <= 0.01e18, "InvalidJrtFee");
        require(feeSrt <= 0.01e18, "InvalidSrtFee");
        exitFeeJrt = feeJrt;
        exitFeeSrt = feeSrt;
        emit ExitFeesSet(feeJrt, feeSrt);
    }

    /// @notice Sets the Junior PPS threshold enforced after deposits and Junior withdrawals.
    function setJrtShortfallPausePrice (uint256 jrtShortfallPausePrice_) external onlyRole(PAUSER_ROLE) {
        // Validate against the same stored price as shortfallCheck, which rejects equality.
        (uint256 jrtNav,,) = accounting.totalAssetsT0();
        uint256 jrtPrice = calculatePricePerShare(jrtNav, jrtVault.totalSupply(), baseAssetDecimals);
        require(jrtShortfallPausePrice_ < jrtPrice, "ShortfallPriceTooLarge");
        jrtShortfallPausePrice = jrtShortfallPausePrice_;
        emit JrtShortfallPausePriceSet(jrtShortfallPausePrice_);
    }

    /// @notice Updates the valuation price and pauses activities if valuation loss is detected
    /// @dev Only callable by the valuation keeper. Automatically disables junior withdrawals and senior deposits upon entering valuation loss state
    /// @param valuationPrice The new valuation price in 18 decimals (1e18 = $1)
    function setValuationPrice (uint128 valuationPrice) external onlyValuationKeeper {
        bool valuationLossEntered = accounting.setValuationPrice(valuationPrice);
        if (valuationLossEntered) {
            actionsJrt.isWithdrawEnabled = false;
            actionsSrt.isDepositEnabled  = false;
            emit WithdrawalsStateChanged(address(jrtVault), false);
            emit DepositsStateChanged(address(srtVault), false);
        }
    }

    /// @dev Requires Junior PPS to remain above the shortfall threshold after deposits and Junior withdrawals.
    function shortfallCheck (bool isJrt_, bool isDeposit_) internal view {
        if (!isJrt_ && !isDeposit_) {
            // Senior withdrawals remain allowed regardless of Junior PPS.
            return;
        }
        (uint256 jrtNav,,) = accounting.totalAssetsT0();
        uint256 jrtPrice = calculatePricePerShare(jrtNav, jrtVault.totalSupply(), baseAssetDecimals);
        if (jrtPrice <= jrtShortfallPausePrice) {
            revert Shortfall(jrtPrice);
        }
    }

    /// @dev Returns price per share scaled to 18 decimals regardless of base asset decimals
    function calculatePricePerShare (uint256 assets, uint256 supply, uint256 assetsDecimals) internal pure returns (uint256) {
        return supply == 0
            ? 1e18
            : Math.mulDiv(assets, 10**(18 - assetsDecimals) * 1e18, supply, Math.Rounding.Floor);
    }
}
