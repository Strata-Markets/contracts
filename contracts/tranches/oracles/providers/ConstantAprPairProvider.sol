// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {IStrategyAprPairProvider} from "../../interfaces/IAprPairFeed.sol";
import {IAccessControlManager} from "../../../governance/interfaces/IAccessControlManager.sol";

/**
 * @title Constant APR Pair Provider
 * @notice Stores manually managed target and base APR values.
 */
contract ConstantAprPairProvider is IStrategyAprPairProvider {
    bytes32 public constant UPDATER_FEED_ROLE = keccak256("UPDATER_FEED_ROLE");

    int64 private constant APR_BOUNDARY_MAX = 2e12; // 200%
    int64 private constant APR_BOUNDARY_MIN = -0.5e12; // -50%

    IAccessControlManager public immutable acm;

    int64 public aprTarget;
    int64 public aprBase;

    event AprPairUpdated(
        int64 oldAprTarget, int64 oldAprBase, int64 newAprTarget, int64 newAprBase
    );

    error AccessControlUnauthorizedAccount(address account, bytes32 neededRole);
    error ZeroAddress();

    modifier onlyRole(bytes32 role) {
        if (!acm.hasRole(role, msg.sender)) {
            revert AccessControlUnauthorizedAccount(msg.sender, role);
        }
        _;
    }

    constructor(IAccessControlManager acm_, int64 aprTarget_, int64 aprBase_) {
        if (address(acm_) == address(0)) {
            revert ZeroAddress();
        }

        _ensureValid(aprTarget_);
        _ensureValid(aprBase_);

        acm = acm_;
        aprTarget = aprTarget_;
        aprBase = aprBase_;
    }

    function getAprPair()
        external
        view
        returns (int64 aprTarget_, int64 aprBase_, uint64 timestamp)
    {
        timestamp = uint64(block.timestamp);
        aprTarget_ = aprTarget;
        aprBase_ = aprBase;
    }

    function setAprPair(int64 newAprTarget, int64 newAprBase)
        external
        onlyRole(UPDATER_FEED_ROLE)
    {
        _ensureValid(newAprTarget);
        _ensureValid(newAprBase);

        int64 oldAprTarget = aprTarget;
        int64 oldAprBase = aprBase;
        aprTarget = newAprTarget;
        aprBase = newAprBase;

        emit AprPairUpdated(oldAprTarget, oldAprBase, newAprTarget, newAprBase);
    }

    function _ensureValid(int64 apr) private pure {
        require(APR_BOUNDARY_MIN <= apr && apr <= APR_BOUNDARY_MAX, "InvalidApr");
    }
}
