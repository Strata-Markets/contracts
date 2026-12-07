// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {IStrategyAprPairProvider} from "../../interfaces/IAprPairFeed.sol";
import {IAccessControlManager} from "../../../governance/interfaces/IAccessControlManager.sol";
import {IsUSDe} from "../ethena/IsUSDe.sol";
import {VestingAprProviderLib} from "../../oracles/providers/VestingAprProviderLib.sol";

/// @title K3AprPairProviderZero
/// @notice APR provider for the K3 CDO with a zero benchmark and a projected base APR.
/// @dev Both APR pair functions return zero as the target (benchmark) APR. The base APR still
///      drives accounting projection between K3 epoch settlements and is also shown by CDOLens.
///      A positive baseAPR overrides the estimate; zero uses the current sUSDe vesting APR plus
///      bonusAPR. K3 yield cannot be derived on-chain yet, so the keeper should use a conservative
///      estimate: overestimating realized yield can cause a downward adjustment at settlement.
///      APR values use the SD7x12 format (1e12 = 100%).
contract K3AprPairProviderZero is IStrategyAprPairProvider {

    uint256 private constant VESTING_PERIOD_sUSDe = 8 hours;
    bytes32 public constant UPDATER_FEED_ROLE = keccak256("UPDATER_FEED_ROLE");

    /// @notice Maximum configured base APR or bonus APR: 40%.
    /// @dev Does not cap the base APR calculated from sUSDe vesting APR plus bonusAPR.
    int64 public constant APR_MAX = 0.4e12;

    IsUSDe public immutable sUSDe;

    IAccessControlManager public immutable acm;

    /// @notice Base APR override for accounting and UI; zero uses sUSDe vesting APR plus bonusAPR.
    int64 public baseAPR;

    /// @notice Additional APR added to the sUSDe vesting APR to estimate the base APR.
    int64 public immutable bonusAPR;

    event BaseAPRUpdated(int64 oldApr, int64 newApr);

    error AccessControlUnauthorizedAccount(address account, bytes32 neededRole);
    error InvalidApr(int64 apr);

    modifier onlyRole(bytes32 role) {
        if (!acm.hasRole(role, msg.sender)) {
            revert AccessControlUnauthorizedAccount(msg.sender, role);
        }
        _;
    }

    /// @dev The base APR initially uses sUSDe vesting APR plus bonusAPR; the benchmark stays zero.
    constructor(IAccessControlManager acm_, IsUSDe sUSDe_, int64 bonusAPR_) {
        require(address(acm_) != address(0), "ZeroAddress");
        require(address(sUSDe_) != address(0), "ZeroAddress");
        acm = acm_;
        sUSDe = sUSDe_;

        ensureValid(bonusAPR_);
        bonusAPR = bonusAPR_;
    }

    /// @inheritdoc IStrategyAprPairProvider
    /// @dev Returns a zero benchmark and the effective base APR used for accounting projection.
    function getAprPair()
        external
        view
        returns (int64 aprTarget, int64 aprBase, uint64 timestamp)
    {
        aprTarget = 0;
        aprBase = getAPRBaseProjected();
        timestamp = uint64(block.timestamp);
    }

    /// @notice Returns the projected APR pair for UI/off-chain display.
    /// @dev Returns the same zero benchmark and effective base APR as getAprPair().
    ///      Read by CDOLens.getAPRs(cdo, true).
    function getAprPairProjected()
        external
        view
        returns (int64 aprTarget, int64 aprBase, uint64 timestamp)
    {
        aprTarget = 0;
        aprBase = getAPRBaseProjected();
        timestamp = uint64(block.timestamp);
    }

    /// @dev Returns the positive base APR override, or sUSDe vesting APR plus bonusAPR.
    function getAPRBaseProjected() internal view returns (int64) {
        if (baseAPR > 0) {
            return baseAPR;
        }
        return bonusAPR + VestingAprProviderLib.getApr(
            sUSDe.lastDistributionTimestamp(),
            VESTING_PERIOD_sUSDe,
            sUSDe.getUnvestedAmount(),
            sUSDe.totalAssets()
        );
    }

    /// @notice Sets the base APR override used by accounting and shown in the UI.
    /// @dev Takes effect in DYSAccounting on its next update. Call accounting.onAprChanged()
    ///      (same role) to apply it immediately. Changes are not applied retroactively.
    /// @param newApr Base APR in SD7x12 format, within [0, APR_MAX]; zero restores the sUSDe-plus-bonus estimate.
    function setBaseAPR(int64 newApr) external onlyRole(UPDATER_FEED_ROLE) {
        ensureValid(newApr);
        emit BaseAPRUpdated(baseAPR, newApr);
        baseAPR = newApr;
    }

    /// @dev Negative values are rejected: DYSAccounting clamps them to 0 and CDOLens casts
    ///      the projected APR to uint256.
    function ensureValid(int64 apr) internal pure {
        if (apr < 0 || apr > APR_MAX) {
            revert InvalidApr(apr);
        }
    }
}
