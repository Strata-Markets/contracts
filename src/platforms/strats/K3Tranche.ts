import { K3TestHelper } from '@s/strategies/k3/K3TestHelper';
import type { ICDO } from '../Tranches';

export const K3Tranche = <ICDO> {
    base: 'USDe',
    fees: {
        retention: {
            jrt: 0.5, // 1 == 100%
            srt: 0.5,
        },
        performanceFee: 0.05, // 1 === 100%
    },
    minimumJrtSrtRatioBuffer: 0.08,
    minimumJrtSrtRatio: 0.075,
    riskPremium: {
        x: 0.125,
        y: 0.125,
        k: 0.3,
    },
    jrt: {
        symbol: 'jrUSDe+',
        name: 'Strata Junior USDe+',
        depositsEnabled: true,
        withdrawalsEnabled: true,
        sharesCooldown: [
            { covPct: 15, feeBps: 0, lock: '28days' },
            { covPct: 30, feeBps: 7.5, lock: '14days' },
            { covPct: 0, feeBps: 15, lock: 0 },
        ],
    },
    srt: {
        symbol: 'srUSDe+',
        name: 'Strata Senior USDe+',
        depositsEnabled: true,
        withdrawalsEnabled: true,
        sharesCooldown: [
            { covPct: 15, feeBps: 0, lock: 0 },
            { covPct: 30, feeBps: 2.5, lock: 0 },
            { covPct: 0, feeBps: 5, lock: 0 },
        ],
    },
    accounts: {},
    Feed: {
        name: 'K3 USDe+ CDO APR Pair',
    },
    ContractVersions: {
        accounting: 'dys',
        depositor: 'V4',
        accountingOptions: {
            useNavAtReconciliation: true,
            // Deposits price at the projected NAV, redemptions at the unprojected NAV.
            useConservativeRedemptionPrice: true,
        },
    },
    TestHelper: K3TestHelper,
};
