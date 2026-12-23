// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IUnstakeHandler} from "../../interfaces/cooldown/IUnstakeHandler.sol";
import {IK3Strategy} from "./IK3Strategy.sol";
import {IK3Vault} from "./IK3Vault.sol";

/// @notice User-bound implementation for UnstakeCooldown's K3 request proxies.
/// @dev Pays the lower of the requested and the received USDe. K3 pays out at the settlement price, so the
///      yield of the running epoch would otherwise leave with the user. That surplus goes back to `strategy`.
///      One strategy per k3USDe handler: `strategy` is fixed for every clone behind the beacon.
contract K3CooldownRequestImpl is IUnstakeHandler, Initializable {
    IK3Vault public immutable vault;
    IK3Strategy public immutable strategy;
    IERC20 private immutable ASSET;
    address public handler;
    address public user;
    address public receiver;
    uint256 public requestedAt;
    uint256 public pendingShares;
    bool public pending;
    uint256 public latestRequestId;
    /// @notice The most USDe the open request pays, valued when it was requested. Merged requests add up.
    /// @dev 0 on a request opened before this version: it has no limit and pays everything it received.
    uint256 public payoutLimit;

    constructor(IK3Vault vault_, IK3Strategy strategy_) {
        require(address(vault_) != address(0) && address(strategy_) != address(0), "ZeroAddress");
        _disableInitializers();
        vault = vault_;
        strategy = strategy_;
        ASSET = IERC20(vault_.asset());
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
        // An open request without a limit gets one now. Otherwise the merged shares would be paid without it.
        bool isUnlimited = pending && payoutLimit == 0;
        payoutLimit += vault.convertToAssets(isUnlimited ? pendingShares + shares : shares);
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
        uint256 balanceBefore = ASSET.balanceOf(address(this));
        uint256 shares = vault.maxRedeem(address(this));
        while (shares > 0) {
            pendingShares -= shares;
            vault.redeem(shares, address(this), address(this));
            shares = vault.maxRedeem(address(this));
        }
        // Revert partial claims: the manager pools the proxy after any successful finalize.
        require(pendingShares == 0, "RequestPending");
        pending = false;
        uint256 received = ASSET.balanceOf(address(this)) - balanceBefore;
        amount = _limited(received);
        payoutLimit = 0;
        SafeERC20.safeTransfer(ASSET, receiver, amount);
        uint256 surplus = received - amount;
        if (surplus > 0) {
            SafeERC20.safeTransfer(ASSET, address(strategy), surplus);
            strategy.returnSurplus();
        }
    }

    /// @notice Estimated payout. It can still go down if an epoch settles at a loss.
    function getPendingAmount() external view returns (uint256) {
        return _limited(vault.convertToAssets(pendingShares));
    }

    function _limited(uint256 assets) internal view returns (uint256) {
        uint256 limit = payoutLimit;
        return limit == 0 ? assets : Math.min(assets, limit);
    }

    function isCooldownActive() public pure returns (bool) {
        return true;
    }
}
