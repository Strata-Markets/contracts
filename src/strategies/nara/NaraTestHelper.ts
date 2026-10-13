import { ITestHelper } from '../interfaces/ITestHelper';
import { $date } from 'dequanto/utils/$date';
import { $bigint } from 'dequanto/utils/$bigint';
import { TEth } from 'dequanto/models/TEth';
import { type $hh } from 'test/tranches/utils/$hh';
import { NaraDeployments } from '@s/deployments/NaraDeployments';
import { ERC20 } from 'dequanto/prebuilt/openzeppelin/ERC20';
import { $erc20 } from '@test/tranches/utils/$erc20';
import { $bigfloat } from 'dequanto/utils/$bigfloat';

const SECONDS_PER_YEAR = 365 * 24 * 60 * 60;

export class NaraTestHelper implements ITestHelper {
    static forked = 'latest' as const;

    private _savedTotalAssets: bigint | null = null;

    constructor (public test: $hh.Test<NaraDeployments>) {

    }
    async getStrategyTokensMain() {
        const { base, naraUSDPlus } = await this.test.factory.ensureUnderlying();
        return {
            base: base.address,
            receipt: naraUSDPlus.address,
        };
    }


    async getStrategyTokensIn() {
        const { strategy } = this.test.tranches;
        const tokens = await strategy.getSupportedTokens();
        return tokens.map(address => ({ address }))
    }
    async getStrategyTokensOut() {
        const { base, naraUSDPlus } = await this.test.factory.ensureUnderlying();
        return [
            {
                ...base,
                cooldown: 'unstake' as const
            },
            naraUSDPlus
        ];
    }

    async distributeRewards (params: {
        assetsBefore?: bigint
        dt: number | string
        amount?: number
        apr?: number | bigint
    }) {
        let { strategy, naraUSDPlus } = await this.test.tranches;

        let dt = typeof params.dt === 'number'
            ? params.dt
            : $date.parseTimespan(params.dt, { get:'s' });

        let assets = params.assetsBefore;

        if (params.apr != null) {

            let apr = typeof params.apr === 'bigint' ? params.apr : $bigint.toWei(params.apr, 12);

            const weiPerDt = $bigfloat
                .from(assets)
                .mul(apr)
                .mul(dt)
                .div(SECONDS_PER_YEAR)
                .div(10**12)
                .toBigInt();

            const nextAssets = assets + weiPerDt;
            const shares = await strategy.convertToTokens(naraUSDPlus.address, nextAssets, 1);

            await $erc20.setBalanceAny(naraUSDPlus as any as ERC20, strategy.address, shares);
            return;
        }
    }

    async getUnderlyingExitFee (tokenOut: TEth.Address) {
        return 0;
    }

    async getUnderlyingUnstakePeriod () {
        // Snapshot NaraUSD+ totalAssets before the cooldown mine so we can
        // restore it in finalizeUnderlyingUnstake, neutralizing vesting drift.
        const { naraUSDPlus } = await this.test.tranches;
        this._savedTotalAssets = await (naraUSDPlus as any).totalAssets();
        return '10days';
    }

    async finalizeUnderlyingUnstake () {
        if (this._savedTotalAssets == null) return;

        // After mining past the vesting window, getUnvestedAmount() is 0
        // and totalAssets = balanceOf(naraUSD, naraUSDPlus). Restore the
        // NaraUSD balance to the pre-mine totalAssets so the exchange rate
        // at finalize matches the rate at request time.
        const { naraUSDPlus } = await this.test.tranches;
        const { naraUSD } = await this.test.factory.ensureUnderlying();
        await $erc20.setBalanceAny(naraUSD as any as ERC20, naraUSDPlus.address, this._savedTotalAssets);
        this._savedTotalAssets = null;
    }

    getSanityAprTarget() {
        return [0, 0.1] as [number, number];
    }
}

