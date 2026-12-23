// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

/// @notice What the K3 exit handler needs from K3Strategy.
interface IK3Strategy {
    /// @notice Stages the USDe that exits earned above the amount they were requested for.
    /// @dev Transfer the USDe to the strategy first. A failed call can be repeated by anyone.
    function returnSurplus() external;
}
