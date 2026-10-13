// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {INaraUSDPlus} from "./INaraUSDPlus.sol";
import {IStrategyAprPairProvider} from "../../interfaces/IAprPairFeed.sol";
import {VestingAprProviderLib} from "../../oracles/providers/VestingAprProviderLib.sol";

/**
 * @title NaraUSD+ AprPairProvider
 * @notice 0% for target APR and base APR from Nara's NaraUSD+
 */
contract NaraUSDPlusAprPairProvider is IStrategyAprPairProvider {
    INaraUSDPlus public immutable naraUSDPlus;

    constructor(INaraUSDPlus _naraUSDPlus) {
        naraUSDPlus = _naraUSDPlus;
    }

    function getAprPair() external view returns (int64 aprTarget, int64 aprBase, uint64 timestamp) {
        timestamp = uint64(block.timestamp);
        aprTarget = 0;
        aprBase = getAPRbase();
    }

    /**
     * @notice Calculates the base APR for NaraUSD+ based on the current vesting amount
     */
    function getAPRbase() public view returns (int64) {
        return VestingAprProviderLib.getApr(
            naraUSDPlus.lastDistributionTimestamp(),
            naraUSDPlus.vestingPeriod(),
            naraUSDPlus.getUnvestedAmount(),
            naraUSDPlus.totalAssets()
        );
    }
}
