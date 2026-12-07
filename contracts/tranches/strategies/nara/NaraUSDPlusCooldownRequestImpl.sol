// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IUnstakeHandler} from "../../interfaces/cooldown/IUnstakeHandler.sol";
import {INaraUSDPlus} from "./INaraUSDPlus.sol";

contract NaraUSDPlusCooldownRequestImpl is IUnstakeHandler, Initializable {
    INaraUSDPlus public immutable naraUSDPlus;

    address public handler;
    address public user;
    address public receiver;
    uint256 public requestedAt;
    bool public pending;

    error HasActiveRequest();

    constructor(INaraUSDPlus naraUSDPlus_) {
        _disableInitializers();
        naraUSDPlus = naraUSDPlus_;
    }

    function initialize(address handler_, address user_) public virtual initializer {
        user = user_;
        handler = handler_;
    }

    function request() external returns (uint256 unlockAt) {
        return request(user);
    }

    function request(address receiver_) public returns (uint256 unlockAt) {
        require(msg.sender == handler, "NotAuthorized");

        uint256 shares = naraUSDPlus.balanceOf(address(this));

        if (isCooldownActive() == false) {
            naraUSDPlus.redeem(shares, receiver_, address(this));
            return block.timestamp;
        }
        naraUSDPlus.cooldownShares(shares);
        requestedAt = block.timestamp;
        receiver = receiver_;
        pending = true;
        return naraUSDPlus.cooldowns(address(this)).cooldownEnd;
    }

    function finalize() external returns (uint256 amount) {
        require(msg.sender == handler, "NotAuthorized");
        // NaraUSD+ stores shares (not assets) during cooldown, and unstake()
        // redeems them at the current exchange rate. Convert to base assets
        // so the caller (UnstakeCooldown) tracks the correct NaraUSD amount.
        uint256 shares = naraUSDPlus.cooldowns(address(this)).sharesAmount;
        amount = naraUSDPlus.previewRedeem(shares);
        naraUSDPlus.unstake(receiver);
        pending = false;
        return amount;
    }

    function getPendingAmount() external view returns (uint256 amount) {
        uint256 shares = naraUSDPlus.cooldowns(address(this)).sharesAmount;
        amount = naraUSDPlus.previewRedeem(shares);
        return amount;
    }

    function isCooldownActive() public view returns (bool) {
        return naraUSDPlus.cooldownDuration() > 0;
    }
}
