// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {MathLib} from "../../utils/MathLib.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IStrataCDO} from "../../interfaces/IStrataCDO.sol";
import {IERC20Cooldown, IUnstakeCooldown} from "../../interfaces/cooldown/ICooldown.sol";
import {ERC4626Strategy} from "../base/ERC4626Strategy.sol";
import {IK3Vault} from "./IK3Vault.sol";

/// @notice K3 strategy for DYSAccounting, valuing unclaimed deposits at their funded asset amount.
contract K3Strategy is ERC4626Strategy {
    /// @notice Assets requested for deposit but not yet claimed as vault shares.
    uint256 public pendingAssets;

    event DepositRequested(uint256 indexed requestId, uint256 assets);
    event DepositsFinalized(uint256 assets, uint256 shares);

    /// @notice Latest settled K3 epoch observed during a successful deposit or withdrawal.
    uint256 public lastObservedEpochId;

    /// @notice Same-epoch gains must exceed 0.5% annualized to update accounting NAV.
    uint256 public constant MIN_MEANINGFUL_APR_BPS = 50;

    /// @notice NAV tolerance of 0.000000001 USDe (18 decimals), covering accumulated deposit and withdrawal rounding.
    uint256 internal constant NAV_ROUNDING_TOLERANCE = 1 gwei;

    constructor(IK3Vault vault) ERC4626Strategy(vault) {}

    function initialize(
        address owner_,
        address acm_,
        IStrataCDO cdo_,
        IERC20Cooldown erc20Cooldown_,
        IUnstakeCooldown unstakeCooldown_
    ) public initializer {
        ERC4626Strategy_init(owner_, acm_, cdo_, erc20Cooldown_, unstakeCooldown_);
    }

    /// @notice Estimates withdrawal capacity from held shares and the oldest claimable deposit.
    /// @dev Unsettled deposits count toward NAV but cannot fund withdrawals or be cancelled.
    ///      maxDeposit includes the original asset amount of the oldest claimable deposit epoch;
    ///      its shares are claimed by finalizeDeposits before withdrawal.
    ///      This amount may differ from the current asset value of those shares.
    function maxWithdraw(address /*tranche*/, address /*tokenOut*/, uint256 /*tokenAmout*/) external override view returns (uint256 assets) {
        IK3Vault vault = IK3Vault(_shareToken);
        return vault.convertToAssets(
            vault.balanceOf(address(this)) + vault.maxMint(address(this))
        );
    }

    /// @dev The base strategy has already checked the pause flag and transferred the tokens.
    function depositToken(
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address owner
    ) internal override returns (uint256) {
        finalizeDeposits();
        uint256 deposited = token == baseAsset
            ? requestDepositToken(tokenAmount)
            : super.depositToken(tranche, token, tokenAmount, baseAssets, owner);
        lastObservedEpochId = latestSettledEpochId();
        return deposited;
    }

    function withdrawToken(
        address tranche,
        address token,
        uint256 tokenAmount,
        uint256 baseAssets,
        address sender,
        address receiver,
        bool shouldSkipCooldown
    ) internal override returns (uint256) {
        finalizeDeposits();
        uint256 withdrawn = super.withdrawToken(
            tranche, token, tokenAmount, baseAssets, sender, receiver, shouldSkipCooldown
        );
        lastObservedEpochId = latestSettledEpochId();
        return withdrawn;
    }


    /// @dev Reserve withdrawals must claim settled deposit epochs first.
    function reduceReserve(address token, uint256 tokenAmount, address receiver) public override onlyCDO {
        finalizeDeposits();
        super.reduceReserve(token, tokenAmount, receiver);
    }

    /// @dev Requests a deposit using assets already transferred to this strategy.
    ///      Count the assets actually credited by the vault.
    function requestDepositToken(uint256 assets) internal returns (uint256 received) {
        IK3Vault vault = IK3Vault(_shareToken);
        SafeERC20.forceApprove(IERC20(baseAsset), address(vault), assets);

        uint256 requestId = vault.requestDeposit(assets, address(this), address(this));
        received = assets;
        pendingAssets += received;
        emit DepositRequested(requestId, received);
    }

    /// @dev Claims every settled deposit epoch to this strategy.
    function finalizeDeposits() internal returns (uint256 assets, uint256 shares) {
        IK3Vault vault = IK3Vault(_shareToken);
        uint256 claimable = vault.maxDeposit(address(this));
        while (claimable > 0) {
            pendingAssets -= claimable;
            assets += claimable;
            shares += vault.deposit(claimable, address(this));
            claimable = vault.maxDeposit(address(this));
        }
        if (assets > 0) {
            emit DepositsFinalized(assets, shares);
        }
    }

    /// @notice Closing an epoch opens the next one before the closed epoch is settled.
    function latestSettledEpochId() public view returns (uint256) {
        IK3Vault vault = IK3Vault(_shareToken);
        uint256 frozenEpochId = vault.frozenEpochId();
        return frozenEpochId == 0 ? uint256(vault.currentEpochId()) - 1 : frozenEpochId - 1;
    }

    /// @notice Returns live NAV for a new settlement, losses, or meaningful same-epoch gains.
    /// @dev Small same-epoch NAV changes within NAV_ROUNDING_TOLERANCE leave accounting in projection.
    ///      The timestamp should be DYSAccounting's lastReconciliation (useNavAtReconciliation enabled).
    ///      With no NAV or elapsed-time baseline, return live NAV without annualizing.
    ///      Views and reserve withdrawals do not update lastObservedEpochId.
    function totalAssets(uint256 nav, uint256 timestamp) public view override returns (uint256) {
        uint256 liveNav = totalAssets();

        if (latestSettledEpochId() > lastObservedEpochId || nav == 0) {
            // Return live NAV for a newly settled epoch or when tracked NAV is zero.
            return liveNav;
        }

        uint256 delta = liveNav > nav ? liveNav - nav : nav - liveNav;
        if (delta <= NAV_ROUNDING_TOLERANCE) {
            return nav;
        }

        if (timestamp >= block.timestamp || liveNav < nav) {
            // Return live NAV if no time has elapsed or NAV has dropped.
            return liveNav;
        }

        int256 apr = MathLib.calcAprFromExchangeRates(nav, liveNav, timestamp, block.timestamp);
        // MathLib returns APR scaled by 1e12; one basis point equals 1e8.
        if (apr > int256(MIN_MEANINGFUL_APR_BPS * 1e8)) {
            return liveNav;
        }

        return nav;
    }

    function totalAssets() public view override returns (uint256) {
        return super.totalAssets() + pendingAssets;
    }
}
