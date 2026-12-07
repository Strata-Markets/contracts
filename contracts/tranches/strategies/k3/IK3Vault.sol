// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

/// @notice Epoch-staged asynchronous vault operations used by the K3 adapters.
interface IK3Vault is IERC4626 {
    function currentEpochId() external view returns (uint40);
    function frozenEpochId() external view returns (uint40);
    function requestDeposit(uint256 assets, address controller, address owner)
        external
        returns (uint256);
    function requestRedeem(uint256 shares, address controller, address owner)
        external
        returns (uint256);
    function pendingDepositRequest(uint256 requestId, address controller)
        external
        view
        returns (uint256);
    function claimableDepositRequest(uint256 requestId, address controller)
        external
        view
        returns (uint256);
    function pendingRedeemRequest(uint256 requestId, address controller)
        external
        view
        returns (uint256);
    function claimableRedeemRequest(uint256 requestId, address controller)
        external
        view
        returns (uint256);
}
