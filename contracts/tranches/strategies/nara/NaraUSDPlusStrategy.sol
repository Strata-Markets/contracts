// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IStrataCDO} from "../../interfaces/IStrataCDO.sol";
import {IERC20Cooldown, IUnstakeCooldown} from "../../interfaces/cooldown/ICooldown.sol";
import {ERC4626Strategy} from "../base/ERC4626Strategy.sol";

contract NaraUSDPlusStrategy is ERC4626Strategy {

    constructor (IERC4626 vault) ERC4626Strategy(vault) {

    }

    function initialize(
        address owner_,
        address acm_,
        IStrataCDO cdo_,
        IERC20Cooldown erc20Cooldown_,
        IUnstakeCooldown unstakeCooldown_
    ) public virtual initializer {
        ERC4626Strategy_init(owner_, acm_, cdo_, erc20Cooldown_, unstakeCooldown_);
    }

    function naraUSDPlus() public view returns (IERC4626) {
        return IERC4626(_shareToken);
    }

    function naraUSD() public view returns (IERC20) {
        return IERC20(baseAsset);
    }

    function naraUSDPlusCooldownJrt() public view returns (uint256) {
        return sharesCooldownJrt;
    }

    function naraUSDPlusCooldownSrt() public view returns (uint256) {
        return sharesCooldownSrt;
    }

}
