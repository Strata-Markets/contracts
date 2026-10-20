import { ITestHelper } from '../interfaces/ITestHelper';
import { TEth } from 'dequanto/models/TEth';
import { $bigint } from 'dequanto/utils/$bigint';
import { $address } from 'dequanto/utils/$address';
import { $require } from 'dequanto/utils/$require';
import { ERC20 } from 'dequanto/prebuilt/openzeppelin/ERC20';
import { type $hh } from 'test/tranches/utils/$hh';
import { $erc20 } from '@test/tranches/utils/$erc20';
import { K3DeploymentsBase } from '@s/deployments/K3DeploymentsBase';
import { MockK3Vault } from '@0xc/hardhat/MockK3Vault/MockK3Vault';

// StrategyBasicSuite gives the test account 1000 tokens of every strategy input token.
const SUITE_TOKEN_BALANCE = 1000;

/**
 * The K3 vault (USDe+) is an epoch-based ERC-7540 vault. Deposits and redemptions are requests
 * that become claimable only after the vault's `smartAccount` closes and settles the epoch.
 * On a fork we act as that operator, reading its address from the vault, and repeat the
 * mainnet flow: closeEpoch -> move USDe in for redemptions -> settleEpoch.
 */
export class K3TestHelper implements ITestHelper {
    static forked = 'latest' as const;

    constructor (public test: $hh.Test<K3DeploymentsBase>) {

    }

    async getStrategyTokensMain() {
        const { base, k3Vault } = await this.test.factory.ensureUnderlying();
        return {
            base: base.address,
            receipt: k3Vault.address,
        };
    }

    async getStrategyTokensIn() {
        const { strategy } = this.test.tranches;
        const tokens = await strategy.getSupportedTokens();
        return tokens.map(address => ({ address }));
    }

    async getStrategyTokensOut() {
        const { base, k3Vault } = await this.test.factory.ensureUnderlying();
        return [
            {
                address: base.address,
                cooldown: 'unstake' as const
            },
            {
                address: k3Vault.address,
            }
        ];
    }

    /**
     * The suite writes a USDe+ balance straight into storage, so it is not part of totalSupply.
     * Back it with real vault state: a seeder deposits USDe through a full epoch, then the seeder's
     * shares are moved out of its balance. The net effect equals the seeder sending its USDe+ to
     * the test account, so supply, NAV and balances stay consistent.
     */
    async setup () {
        const { base, k3Vault } = await this.test.factory.ensureUnderlying();
        const vault = this.vault(k3Vault.address);
        const seeder = await this.test.createAccount('k3-seeder');
        const sharesExpected = $bigint.toWei(SUITE_TOKEN_BALANCE, await vault.decimals());

        $require.eq(await vault.totalSupply(), 0n, `Seeding assumes an empty K3 vault (price 1:1)`);

        const assets = $bigint.toWei(SUITE_TOKEN_BALANCE, 18);
        const usde = new ERC20(base.address, this.test.client);
        await $erc20.setBalanceAny(usde, seeder, assets);
        await usde.$receipt().approve(seeder, vault.address, assets);
        await vault.$receipt().requestDeposit(seeder, assets, seeder.address, seeder.address);

        await this.settleEpoch();

        await vault.$receipt().deposit(seeder, await vault.maxDeposit(seeder.address), seeder.address);
        $require.eq(await vault.balanceOf(seeder.address), sharesExpected, `Seeder received unexpected USDe+ amount`);
        await $erc20.setBalanceAny(vault as any as ERC20, seeder, 0n);
    }

    /**
     * K3 exposes no on-chain APR (the provider returns 0), so the suite asks for zero rewards.
     * Settling here at the unchanged price makes the pending strategy deposits claimable,
     * which the redemption step needs.
     */
    async distributeRewards (params: {
        assetsBefore?: bigint
        dt: number | string
        amount?: number
        apr?: number | bigint
    }) {
        await this.settleEpoch();
        return {
            navGainExpect: 0n
        };
    }

    async getUnderlyingExitFee (tokenOut: TEth.Address) {
        return 0;
    }

    async getUnderlyingUnstakePeriod () {
        // K3CooldownRequestImpl.request() returns block.timestamp + 1 as the retry time.
        return '2s';
    }

    async finalizeUnderlyingUnstake () {
        await this.settleEpoch();
    }

    getSanityAprTarget() {
        return [0, 0.1] as [number, number];
    }

    getSanityAprBase() {
        return [0, 0.3] as [number, number];
    }

    /**
     * Same operator steps as the mainnet dry run on Oct 15 (epochs 1 and 2):
     * closeEpoch -> move USDe into the vault to cover redemptions -> settleEpoch at the current NAV.
     * The vault sends any surplus back to the operator during settlement.
     */
    private async settleEpoch () {
        const { base, k3Vault } = await this.test.factory.ensureUnderlying();
        const vault = this.vault(k3Vault.address);
        const operator = await this.getOperator();

        await this.test.client.debug.setBalance(operator.address, 10n ** 18n);
        await vault.$receipt().closeEpoch(operator);

        const usde = new ERC20(base.address, this.test.client);
        const operatorBalance = await usde.balanceOf(operator.address);
        if (operatorBalance > 0n) {
            await usde.$receipt().transfer(operator, vault.address, operatorBalance);
        }

        const epochId = await vault.frozenEpochId();
        const nav = await vault.totalAssets();
        await vault.$receipt().settleEpoch(operator, epochId, nav);
    }

    private async getOperator () {
        const { k3Vault } = await this.test.factory.ensureUnderlying();
        const address = await this.vault(k3Vault.address).smartAccount();
        $require.True($address.isEmpty(address) === false, `K3 vault has no smartAccount`);
        return {
            address,
            type: 'impersonated'
        } as TEth.IAccount;
    }

    private vault (address: TEth.Address) {
        return new MockK3Vault(address, this.test.client);
    }
}
