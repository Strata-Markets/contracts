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
        x: 0.10,
        y: 0.125,
        k: 0.3,
    },
    jrt: {
        symbol: 'jrUSDe+',
        name: 'Strata Junior USDe+',
        depositsEnabled: true,
        withdrawalsEnabled: true,
        sharesCooldown: [
            { covPct: 10, feeBps: 0, lock: '28days' },
            { covPct: 25, feeBps: 0, lock: '14days' },
            { covPct: 0, feeBps: 0, lock: '7days' },
        ],
    },
    srt: {
        symbol: 'srUSDe+',
        name: 'Strata Senior USDe+',
        depositsEnabled: true,
        withdrawalsEnabled: true,
        sharesCooldown: [
            { covPct: 10, feeBps: 0, lock: 0 },
            { covPct: 25, feeBps: 0, lock: 0 },
            { covPct: 0, feeBps: 0, lock: 0 },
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
            useBenchmark: true,
            // Deposits use max(live NAV, settled NAV); redemptions use min(live NAV, settled NAV).
            useConservativePrice: true,
        },
    },
    TestHelper: K3TestHelper,
};
