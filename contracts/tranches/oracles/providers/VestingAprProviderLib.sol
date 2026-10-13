// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

/**
 * @title Calculates APR from a linear vesting schedule
 * @notice Shared by sUSDe, sNUSD, NaraUSD+ and future StakedUSDe-fork APR providers
 */
library VestingAprProviderLib {
    uint256 constant SECONDS_PER_YEAR = 31_536_000;

    /**
     * @notice Calculates annualized yield rate from an active vesting schedule
     * @param t0 Timestamp when the current vesting started (lastDistributionTimestamp)
     * @param vestingPeriod Duration of the vesting window in seconds
     * @param unvestedAmount Remaining amount still vesting
     * @param totalAssets Total assets in the vault
     * @return The APR as int64, scaled by 1e12 (12 decimal places)
     */
    function getApr(
        uint256 t0,
        uint256 vestingPeriod,
        uint256 unvestedAmount,
        uint256 totalAssets
    ) internal view returns (int64) {
        uint256 deltaT = block.timestamp - t0;

        if (deltaT >= vestingPeriod) {
            return 0;
        }

        uint256 apr = unvestedAmount * SECONDS_PER_YEAR * 1e18
            / (vestingPeriod - deltaT)
            / totalAssets;

        return int64(int256(apr * 1e12 / 1e18));
    }
}
