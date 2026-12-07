// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {IsNUSD} from "./IsNUSD.sol";
import {IsUSDe} from "../ethena/IsUSDe.sol";
import {IStrategyAprPairProvider} from "../../interfaces/IAprPairFeed.sol";
import {VestingAprProviderLib} from "../../oracles/providers/VestingAprProviderLib.sol";

/**
 * @title sNUSD AprPairProvider
 * @notice Fetches target APR from Ethena's sUSDe and base APR from Neutrl's sNUSD
 */
contract sNUSDAprPairProvider is IStrategyAprPairProvider {
    uint256 constant VESTING_PERIOD_sUSDe = 8 hours;

    IsUSDe public immutable sUSDe;
    IsNUSD public immutable sNUSD;

    constructor(IsUSDe _sUSDe, IsNUSD _sNUSD) {
        sUSDe = _sUSDe;
        sNUSD = _sNUSD;
    }

    function getAprPair() external view returns (int64 aprTarget, int64 aprBase, uint64 timestamp) {
        timestamp = uint64(block.timestamp);
        aprTarget = getAPRtarget();
        aprBase = getAPRbase();
    }

    /**
     * @notice Calculates the target APR based on Ethena's sUSDe vesting
     */
    function getAPRtarget() public view returns (int64) {
        return VestingAprProviderLib.getApr(
            sUSDe.lastDistributionTimestamp(),
            VESTING_PERIOD_sUSDe,
            sUSDe.getUnvestedAmount(),
            sUSDe.totalAssets()
        );
    }

    /**
     * @notice Calculates the base APR for sNUSD based on the current vesting amount
     */
    function getAPRbase() public view returns (int64) {
        return VestingAprProviderLib.getApr(
            sNUSD.lastDistributionTimestamp(),
            sNUSD.vestingPeriod(),
            sNUSD.getUnvestedAmount(),
            sNUSD.totalAssets()
        );
    }
}
