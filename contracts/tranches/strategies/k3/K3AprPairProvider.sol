// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {IStrategyAprPairProvider} from "../../interfaces/IAprPairFeed.sol";
import {IAccessControlManager} from "../../../governance/interfaces/IAccessControlManager.sol";
import {IsUSDe} from "../ethena/IsUSDe.sol";
import {VestingAprProviderLib} from "../../oracles/providers/VestingAprProviderLib.sol";

/// @title K3AprPairProvider
/// @notice APR provider for the K3 CDO with an sUSDe benchmark and optional base APR overrides.
/// @dev K3 yield cannot be derived on-chain yet, so the keeper can set both values:
///      - baseAPR: conservative estimate used by the accounting via getAprPair(). In DYSAccounting it
///        drives the projection, so the tranche PPS rises slowly between K3 epoch settlements and
///        mid-epoch deposits enter at the projected price. If it overestimates the realized yield,
///        the next K3 settlement trues the projection down and mid-epoch depositors lose the
///        difference, so keep it on the low side.
///      - baseAPRProjected: optimistic estimate for the UI via getAprPairProjected(), read by CDOLens.
///      The target APR is the current sUSDe vesting APR plus bonusAPR.
///      A zero baseAPR uses this benchmark; a zero baseAPRProjected uses the effective base APR.
///      APR values use the SD7x12 format (1e12 = 100%).
contract K3AprPairProvider is IStrategyAprPairProvider {

    uint256 private constant VESTING_PERIOD_sUSDe = 8 hours;
    bytes32 public constant UPDATER_FEED_ROLE = keccak256("UPDATER_FEED_ROLE");

    /// @notice Maximum configured base APR, projected base APR, or bonus APR: 40%.
    /// @dev Does not cap the calculated benchmark APR.
    int64 public constant APR_MAX = 0.4e12;

    IsUSDe public immutable sUSDe;

    IAccessControlManager public immutable acm;

    /// @notice Conservative base APR override; zero uses the benchmark APR.
    int64 public baseAPR;

    /// @notice Additional APR added to the sUSDe APR to calculate the benchmark APR.
    int64 public immutable bonusAPR;

    /// @notice Optimistic base APR override for the UI; zero uses the effective accounting APR.
    int64 public baseAPRProjected;

    event BaseAPRUpdated(int64 oldApr, int64 newApr);
    event BaseAPRProjectedUpdated(int64 oldApr, int64 newApr);

    error AccessControlUnauthorizedAccount(address account, bytes32 neededRole);
    error InvalidApr(int64 apr);

    modifier onlyRole(bytes32 role) {
        if (!acm.hasRole(role, msg.sender)) {
            revert AccessControlUnauthorizedAccount(msg.sender, role);
        }
        _;
    }

    /// @dev Both overrides start at zero, so accounting and UI initially use the benchmark APR.
    constructor(IAccessControlManager acm_, IsUSDe sUSDe_, int64 bonusAPR_) {
        require(address(acm_) != address(0), "ZeroAddress");
        require(address(sUSDe_) != address(0), "ZeroAddress");
        acm = acm_;
        sUSDe = sUSDe_;

        ensureValid(bonusAPR_);
        bonusAPR = bonusAPR_;
    }

    /// @notice Sets the conservative base APR used by the accounting
    /// @dev Takes effect in DYSAccounting on its next update. Call accounting.onAprChanged()
    ///      (same role) to apply it immediately. Changes are not applied retroactively.
    /// @param newApr Base APR in SD7x12 format, within [0, APR_MAX]; zero restores benchmark fallback.
    function setBaseAPR(int64 newApr) external onlyRole(UPDATER_FEED_ROLE) {
        ensureValid(newApr);
        emit BaseAPRUpdated(baseAPR, newApr);
        baseAPR = newApr;
    }

    /// @notice Sets the optimistic base APR shown in the UI
    /// @param newApr Projected APR in SD7x12 format, within [0, APR_MAX]; zero restores accounting fallback.
    function setBaseAPRProjected(int64 newApr) external onlyRole(UPDATER_FEED_ROLE) {
        ensureValid(newApr);
        emit BaseAPRProjectedUpdated(baseAPRProjected, newApr);
        baseAPRProjected = newApr;
    }

    /// @inheritdoc IStrategyAprPairProvider
    /// @dev Used by the AprPairFeed and the accounting. Returns the conservative base APR.
    function getAprPair()
        external
        view
        returns (int64 aprTarget, int64 aprBase, uint64 timestamp)
    {
        aprTarget = getAPRbenchmark();
        aprBase = baseAPR > 0 ? baseAPR : aprTarget;
        timestamp = uint64(block.timestamp);
    }

    /// @notice Returns the projected APR pair for UI/off-chain display.
    /// @dev Same shape as getAprPair(), but with the optimistic base APR.
    ///      Read by CDOLens.getAPRs(cdo, true).
    function getAprPairProjected()
        external
        view
        returns (int64 aprTarget, int64 aprBase, uint64 timestamp)
    {
        aprTarget = getAPRbenchmark();
        aprBase = baseAPRProjected > 0 ? baseAPRProjected : (baseAPR > 0 ? baseAPR : aprTarget);
        timestamp = uint64(block.timestamp);
    }

    /// @notice Returns the conservative projected base APR used by the accounting
    function getAPRbase() public view returns (int64) {
        return baseAPR > 0 ? baseAPR : getAPRbenchmark();
    }

    /// @notice Returns Ethena's current sUSDe vesting APR plus the configured bonus APR.
    function getAPRbenchmark() public view returns (int64) {
        return bonusAPR + VestingAprProviderLib.getApr(
            sUSDe.lastDistributionTimestamp(),
            VESTING_PERIOD_sUSDe,
            sUSDe.getUnvestedAmount(),
            sUSDe.totalAssets()
        );
    }

    /// @dev Negative values are rejected: DYSAccounting clamps them to 0 and CDOLens casts
    ///      the projected APR to uint256.
    function ensureValid(int64 apr) internal pure {
        if (apr < 0 || apr > APR_MAX) {
            revert InvalidApr(apr);
        }
    }
}
