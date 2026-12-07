// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {IUnstakeHandler} from "../../interfaces/cooldown/IUnstakeHandler.sol";
import {IK3Vault} from "./IK3Vault.sol";

/// @notice User-bound implementation for UnstakeCooldown's K3 request proxies.
contract K3CooldownRequestImpl is IUnstakeHandler, Initializable {
    IK3Vault public immutable vault;
    address public handler;
    address public user;
    address public receiver;
    uint256 public requestedAt;
    uint256 public pendingShares;
    bool public pending;
    uint256 public latestRequestId;

    constructor(IK3Vault vault_) {
        _disableInitializers();
        vault = vault_;
    }

    function initialize(address handler_, address user_) public initializer {
        handler = handler_;
        user = user_;
    }

    function request() external returns (uint256 unlockAt) {
        return request(user);
    }

    function request(address receiver_) public returns (uint256 unlockAt) {
        require(msg.sender == handler, "NotAuthorized");
        require(!pending || receiver == receiver_, "ReceiverChanged");
        uint256 shares = vault.balanceOf(address(this));
        latestRequestId = vault.requestRedeem(shares, address(this), address(this));
        pendingShares += shares;
        receiver = receiver_;
        requestedAt = block.timestamp;
        pending = true;
        // A future timestamp keeps the request in UnstakeCooldown. This is a retry time,
        // not a settlement promise: finalize reverts until every epoch is claimable.
        return block.timestamp + 1;
    }

    /// @notice Whether all outstanding K3 redemption requests have settled and can be claimed.
    function isClaimable() external view returns (bool) {
        // Epochs settle in order, so readiness of the latest request covers earlier requests too.
        return pending && vault.claimableRedeemRequest(latestRequestId, address(this)) > 0;
    }

    function finalize() external returns (uint256 amount) {
        require(msg.sender == handler, "NotAuthorized");
        require(pending, "NoActiveRequest");
        uint256 shares = vault.maxRedeem(address(this));
        while (shares > 0) {
            pendingShares -= shares;
            amount += vault.redeem(shares, receiver, address(this));
            shares = vault.maxRedeem(address(this));
        }
        // Revert partial claims: the manager pools the proxy after any successful finalize.
        require(pendingShares == 0, "RequestPending");
        pending = false;
    }

    /// @notice Estimated assets; the final amount is determined by each epoch's settlement.
    function getPendingAmount() external view returns (uint256) {
        return vault.convertToAssets(pendingShares);
    }

    function isCooldownActive() public pure returns (bool) {
        return true;
    }
}
