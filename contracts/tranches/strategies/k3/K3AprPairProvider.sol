// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {IStrategyAprPairProvider} from "../../interfaces/IAprPairFeed.sol";

/// @notice K3 has no benchmark APR; base APR is zero until a source is available.
contract K3AprPairProvider is IStrategyAprPairProvider {
    function getAprPair()
        external
        view
        returns (int64 aprTarget, int64 aprBase, uint64 timestamp)
    {
        return (0, 0, uint64(block.timestamp));
    }

    function getAPRbase() public pure returns (int64) {
        return 0;
    }
}
