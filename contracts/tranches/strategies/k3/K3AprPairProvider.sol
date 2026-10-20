// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {IStrategyAprPairProvider} from "../../interfaces/IAprPairFeed.sol";
import {IAccessControlManager} from "../../../governance/interfaces/IAccessControlManager.sol";

/// @title K3AprPairProvider
/// @notice APR provider for the K3 CDO with manually managed base APRs.
/// @dev K3 yield can't be derived on-chain yet, so the keeper sets both values:
///      - baseAPR: conservative estimate used by the accounting via getAprPair(). In DYSAccounting it
///        drives the projection, so the tranche PPS rises slowly between K3 epoch settlements and
///        mid-epoch deposits enter at the projected price. If it overestimates the realized yield,
///        the next K3 settlement trues the projection down and mid-epoch depositors lose the
///        difference, so keep it on the low side.
///      - baseAPRProjected: optimistic estimate for the UI via getAprPairProjected(), read by CDOLens.
///      K3 has no benchmark, so the target APR is always 0.
///      APR values use the SD7x12 format (1e12 = 100%).
contract K3AprPairProvider is IStrategyAprPairProvider {
    bytes32 public constant UPDATER_FEED_ROLE = keccak256("UPDATER_FEED_ROLE");

    /// @notice Maximum allowed APR: 40% (same bound as SaturnAprPairProvider)
    int64 public constant APR_MAX = 0.4e12;

    /// @notice Static target APR: always 0 (no benchmark for K3)
    int64 public constant targetAPR = 0;

    IAccessControlManager public immutable acm;

    /// @notice Conservative base APR used by the accounting
    int64 public baseAPR;

    /// @notice Optimistic base APR shown in the UI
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

    /// @dev Both APRs start at 0 and are set by the keeper after deployment.
    constructor(IAccessControlManager acm_) {
        require(address(acm_) != address(0), "ZeroAddress");
        acm = acm_;
    }

    /// @notice Sets the conservative base APR used by the accounting
    /// @dev Takes effect in DYSAccounting on its next update. Call accounting.onAprChanged()
    ///      (same role) to apply it immediately. Changes are not applied retroactively.
    /// @param newApr The new base APR in SD7x12 format, within [0, APR_MAX]
    function setBaseAPR(int64 newApr) external onlyRole(UPDATER_FEED_ROLE) {
        ensureValid(newApr);
        emit BaseAPRUpdated(baseAPR, newApr);
        baseAPR = newApr;
    }

    /// @notice Sets the optimistic base APR shown in the UI
    /// @param newApr The new projected base APR in SD7x12 format, within [0, APR_MAX]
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
        return (targetAPR, baseAPR, uint64(block.timestamp));
    }

    /// @notice Returns the projected APR pair for UI/off-chain display.
    /// @dev Same shape as getAprPair(), but with the optimistic base APR.
    ///      Read by CDOLens.getAPRs(cdo, true).
    function getAprPairProjected()
        external
        view
        returns (int64 aprTarget, int64 aprBase, uint64 timestamp)
    {
        return (targetAPR, baseAPRProjected, uint64(block.timestamp));
    }

    /// @notice Returns the conservative base APR used by the accounting
    function getAPRbase() public view returns (int64) {
        return baseAPR;
    }

    /// @dev Negative values are rejected: DYSAccounting clamps them to 0 and CDOLens casts
    ///      the projected APR to uint256.
    function ensureValid(int64 apr) internal pure {
        if (apr < 0 || apr > APR_MAX) {
            revert InvalidApr(apr);
        }
    }
}
