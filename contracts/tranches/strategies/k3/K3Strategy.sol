// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IStrataCDO} from "../../interfaces/IStrataCDO.sol";
import {IERC20Cooldown, IUnstakeCooldown} from "../../interfaces/cooldown/ICooldown.sol";
import {ERC4626Strategy} from "../base/ERC4626Strategy.sol";
import {IK3Strategy} from "./IK3Strategy.sol";
import {IK3Vault} from "./IK3Vault.sol";

/// @notice K3 strategy for DYSAccounting.
/// @dev NAV is epoch based. k3USDe's price only moves at `settleEpoch`, so a gain is reported only when an
///      epoch settled after the last booking. The CDO marks the epoch through `onAccountingUpdated`. Anything
///      that arrives in between (donations, returned exit surplus) waits for the next settlement.
///      USDe deposits are staged at face and earn nothing until settlement.
///      A USDe exit is paid at most the amount it was requested for. What it earned above that comes back
///      through `returnSurplus`.
contract K3Strategy is ERC4626Strategy, IK3Strategy {
    /// @notice Assets requested for deposit but not yet claimed as vault shares.
    uint256 public pendingAssets;

    event DepositRequested(uint256 indexed requestId, uint256 assets);
    event DepositsFinalized(uint256 assets, uint256 shares);

    /// @notice Latest settled K3 epoch that the accounting has booked.
    uint256 public lastObservedEpochId;

    /// @notice NAV tolerance of 1e-9 base-asset units (minimum 1 raw unit), covering own-flow rounding.
    uint256 internal immutable NAV_ROUNDING_TOLERANCE;

    /// @dev Bounds the claim loop so a vault whose claims do not advance cannot exhaust gas.
    uint256 private constant MAX_CLAIMS_PER_CALL = 32;

    constructor(IK3Vault vault) ERC4626Strategy(vault) {
        NAV_ROUNDING_TOLERANCE = baseAssetDecimals > 9 ? 10 ** (baseAssetDecimals - 9) : 1;
    }

    function initialize(
        address owner_,
        address acm_,
        IStrataCDO cdo_,
        IERC20Cooldown erc20Cooldown_,
        IUnstakeCooldown unstakeCooldown_
    ) public initializer {
        ERC4626Strategy_init(owner_, acm_, cdo_, erc20Cooldown_, unstakeCooldown_);
        lastObservedEpochId = latestSettledEpochId();
    }

    /// @notice Deposit capacity for a tranche route.
    /// @dev `tranche == address(0)` is the MultiStrategy rebalancer and skips the tranche pauses. The vault's
    ///      ERC-7540 `maxDeposit` reports claimable deposits, not capacity, so it is not used here.
    ///      A paused k3USDe is not reported.
    function maxDeposit(address tranche, address tokenIn, uint256 /*tokenAmount*/) external view override returns (uint256) {
        if (!supportsToken(tokenIn) || !isTokenEnabledForDeposit(tranche, tokenIn)) return 0;
        return type(uint256).max;
    }

    /// @notice Withdrawal capacity for a tranche route.
    /// @dev Held shares plus the oldest settled deposit epoch, at the current price. Later settled epochs count
    ///      after `finalizeDeposits()`. Staged deposits can't fund withdrawals. A paused k3USDe is not reported.
    function maxWithdraw(address tranche, address tokenOut, uint256 /*tokenAmount*/) external override view returns (uint256) {
        if (!supportsToken(tokenOut) || !isTokenEnabledForWithdrawal(tranche, tokenOut)) return 0;
        return _settledAssets();
    }

    /// @dev The base strategy has already checked the pause flag and transferred the tokens.
    function depositToken(
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address owner
    ) internal override nonReentrant returns (uint256 deposited) {
        _finalizeDeposits();
        deposited = token == baseAsset
            ? requestDepositToken(tokenAmount)
            : super.depositToken(tranche, token, tokenAmount, baseAssets, owner);
        lastObservedEpochId = latestSettledEpochId();
    }

    function withdrawToken(
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address sender,
        address receiver,
        bool shouldSkipCooldown
    ) internal override nonReentrant returns (uint256 withdrawn) {
        _finalizeDeposits();
        withdrawn = super.withdrawToken(
            tranche, token, tokenAmount, baseAssets, sender, receiver, shouldSkipCooldown
        );
        lastObservedEpochId = latestSettledEpochId();
    }

    /// @dev Reserve withdrawals must claim settled deposit epochs first. The accounting books right before this call.
    function reduceReserve(address token, uint256 tokenAmount, address receiver) public override onlyCDO nonReentrant {
        _finalizeDeposits();
        super.reduceReserve(token, tokenAmount, receiver);
        lastObservedEpochId = latestSettledEpochId();
    }

    /// @notice Marks the settled epoch as booked. Called by the CDO right after the accounting was updated.
    /// @dev Also claims settled deposits. Only the oldest settled epoch is valued at the current price, so with a
    ///      claim at every booking no second one waits at face behind it.
    function onAccountingUpdated() external override onlyCDO nonReentrant {
        _finalizeDeposits();
        lastObservedEpochId = latestSettledEpochId();
    }

    /// @dev Requests a deposit using assets already transferred to this strategy.
    ///      Books the nominal amount (the live vault credits requests 1:1).
    function requestDepositToken(uint256 assets) internal returns (uint256 received) {
        IK3Vault vault = IK3Vault(_shareToken);
        SafeERC20.forceApprove(IERC20(baseAsset), address(vault), assets);

        uint256 requestId = vault.requestDeposit(assets, address(this), address(this));
        received = assets;
        pendingAssets += received;
        emit DepositRequested(requestId, received);
    }

    /// @notice Claims settled deposit epochs. Callable by anyone.
    /// @dev NAV-neutral: the oldest settled epoch is already valued at the current price in totalAssets().
    ///      Does not update lastObservedEpochId.
    function finalizeDeposits() external nonReentrant returns (uint256 assets, uint256 shares) {
        return _finalizeDeposits();
    }

    /// @dev Claims settled deposit epochs. Anyone can request a deposit for this strategy, so a claim can be
    ///      larger than `pendingAssets`. A failing claim stops the loop instead of reverting the calling flow.
    ///      The unclaimed epoch stays in `pendingAssets`.
    function _finalizeDeposits() internal returns (uint256 assets, uint256 shares) {
        IK3Vault vault = IK3Vault(_shareToken);
        uint256 claimable = vault.maxDeposit(address(this));
        for (uint256 i; i < MAX_CLAIMS_PER_CALL && claimable > 0; ++i) {
            try vault.deposit(claimable, address(this)) returns (uint256 claimed) {
                shares += claimed;
            } catch {
                break;
            }
            pendingAssets -= Math.min(claimable, pendingAssets);
            assets += claimable;
            claimable = vault.maxDeposit(address(this));
        }
        if (assets > 0) {
            emit DepositsFinalized(assets, shares);
        }
    }

    /// @inheritdoc IK3Strategy
    /// @dev Called by the K3 exit handler while it pays a user, so a k3USDe that refuses (e.g. while paused)
    ///      must not revert. The USDe then stays here, outside NAV, until the next call. Anyone may call it: the
    ///      strategy holds no other USDe between transactions and the staged amount reaches NAV only after the
    ///      next settlement.
    function returnSurplus() external nonReentrant {
        IERC20 asset = IERC20(baseAsset);
        uint256 assets = asset.balanceOf(address(this));
        if (assets == 0) return;
        // Settled deposits first, like in every flow. Only the oldest settled epoch is valued at the current price.
        _finalizeDeposits();
        address vault = _shareToken;
        SafeERC20.forceApprove(asset, vault, assets);
        try IK3Vault(vault).requestDeposit(assets, address(this), address(this)) returns (uint256 requestId) {
            pendingAssets += assets;
            emit DepositRequested(requestId, assets);
        } catch {
            SafeERC20.forceApprove(asset, vault, 0);
        }
    }

    /// @notice Closing an epoch opens the next one before the closed epoch is settled.
    function latestSettledEpochId() public view returns (uint256) {
        IK3Vault vault = IK3Vault(_shareToken);
        uint256 epochId = vault.frozenEpochId();
        if (epochId == 0) epochId = vault.currentEpochId();
        return epochId == 0 ? 0 : epochId - 1;
    }

    /// @notice Returns the live NAV after a new settlement or a loss, otherwise `nav`.
    /// @dev Gains inside an epoch are not yield (donations, returned surplus), so they wait for the next
    ///      settlement. `nav == type(uint256).max` is MultiStrategy's "unchanged" sentinel. The timestamp is ignored.
    function totalAssets(uint256 nav, uint256 /*timestamp*/) public view override returns (uint256) {
        if (nav == 0 || latestSettledEpochId() > lastObservedEpochId) return totalAssets();
        if (nav == type(uint256).max) return nav;
        uint256 liveNav = totalAssets();
        return liveNav + NAV_ROUNDING_TOLERANCE < nav ? liveNav : nav;
    }

    /// @notice Held shares and the oldest settled deposit epoch at the current price, plus staged assets at face.
    function totalAssets() public view override returns (uint256) {
        uint256 pending = pendingAssets;
        return _settledAssets() + pending - Math.min(pending, IK3Vault(_shareToken).maxDeposit(address(this)));
    }

    /// @dev Value of the held shares and of the shares claimable from the oldest settled deposit epoch.
    function _settledAssets() internal view returns (uint256) {
        IK3Vault vault = IK3Vault(_shareToken);
        return vault.convertToAssets(vault.balanceOf(address(this)) + vault.maxMint(address(this)));
    }
}
