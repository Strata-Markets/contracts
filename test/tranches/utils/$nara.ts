
import { MockNaraUSDPlus } from '@0xc/hardhat/MockNaraUSDPlus/MockNaraUSDPlus';
import { TEth } from 'dequanto/models/TEth';
import { ERC20 } from 'dequanto/prebuilt/openzeppelin/ERC20';
import { $bigint } from 'dequanto/utils/$bigint';
import { l } from 'dequanto/utils/$logger';
import { $require } from 'dequanto/utils/$require';

export namespace $nara {
    export async function distribute (naraUSDPlus: MockNaraUSDPlus | any, naraUSD: ERC20 | any, distributor: TEth.IAccount,  amount: number | bigint) {

        await naraUSD.$receipt().approve(distributor, naraUSDPlus.address, $bigint.MAX_UINT256);
        let amountWei = typeof amount === 'number'
            ? $bigint.toWei(amount, 18)
            : amount;

        let balance = await naraUSD.balanceOf(distributor.address);
        if (balance < amountWei) {
            await (naraUSD as any).$receipt().mint(distributor, distributor.address, amountWei);
        }
        l`Distributing yellow<${amount}>`;
        await naraUSDPlus.$receipt().transferInRewards(distributor, amountWei);
    }

    export async function setCooldownDuration (naraUSDPlus: MockNaraUSDPlus, sender: TEth.IAccount, seconds: number) {
        $require.eq(naraUSDPlus.client.platform, 'hardhat');
        await naraUSDPlus.$receipt().setCooldownDuration(sender, seconds);
    }
}
