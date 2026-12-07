// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {EpochStagedERC7540Vault} from "./EpochStagedERC7540Vault.sol";

contract MockK3Vault is EpochStagedERC7540Vault {
    address public smartAccount;

    function initialize(IERC20 asset_, address smartAccount_) external initializer {
        __ERC20_init("K3 Vault", "K3");
        __ERC4626_init(asset_);
        __EpochStagedERC7540Vault_init();
        smartAccount = smartAccount_;
    }

    modifier onlySmartAccount() override {
        require(msg.sender == smartAccount, "NotSmartAccount");
        _;
    }

    function _smartAccount() internal view override returns (address) {
        return smartAccount;
    }
}
