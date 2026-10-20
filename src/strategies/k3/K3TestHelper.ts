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
import { K3AprPairProvider } from '@0xc/hardhat/K3AprPairProvider/K3AprPairProvider';
import { DYSAccounting } from '@0xc/hardhat/DYSAccounting/DYSAccounting';

// StrategyBasicSuite gives the test account 1000 tokens of every strategy input token.
const SUITE_TOKEN_BALANCE = 1000;

// Keeper-set APRs used in the test (the provider deploys with both at 0).
const KEEPER_BASE_APR = 0.05;
const KEEPER_BASE_APR_PROJECTED = 0.1;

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
     * Back it with real vault state: a seeder deposits USDe through a full epoch and the seeder's
     * balance is reduced by the suite's amount. The net effect equals the seeder sending that much
     * USDe+ to the test account, so supply, NAV and balances stay consistent at any vault price.
     */
    async setup () {
        const { base, k3Vault } = await this.test.factory.ensureUnderlying();
        const vault = this.vault(k3Vault.address);
        const seeder = await this.test.createAccount('k3-seeder');
        const sharesNeeded = $bigint.toWei(SUITE_TOKEN_BALANCE, await vault.decimals());

        await this.ensureConservativeRedemption();
        // Deploys with both APRs at 0; act as the keeper so the suite runs with DYS projection on.
        await this.setBaseAprs(KEEPER_BASE_APR, KEEPER_BASE_APR_PROJECTED);
        // Settle an epoch the live operator may have left frozen, so the seed lands in a clean epoch.
        await this.settleFrozenEpoch();

        // Settlement mints floor(assets * (supply + 1) / (nav + 1)) shares; add 1% headroom.
        const [ nav, supply ] = await Promise.all([ vault.totalAssets(), vault.totalSupply() ]);
        const assets = sharesNeeded * (nav + 1n) / (supply + 1n) * 101n / 100n + 1n;

        const usde = new ERC20(base.address, this.test.client);
        await $erc20.setBalanceAny(usde, seeder, assets);
        await usde.$receipt().approve(seeder, vault.address, assets);
        await vault.$receipt().requestDeposit(seeder, assets, seeder.address, seeder.address);

        await this.settleEpoch();

        await vault.$receipt().deposit(seeder, await vault.maxDeposit(seeder.address), seeder.address);
        const seederShares = await vault.balanceOf(seeder.address);
        $require.True(seederShares >= sharesNeeded, `Seeder got ${seederShares} USDe+, needs ${sharesNeeded}`);
        await $erc20.setBalanceAny(vault as any as ERC20, seeder, seederShares - sharesNeeded);
    }

    /**
     * The K3 NAV only moves when the operator settles with a new NAV, so the real strategy gain here
     * is 0. The suite's APR is the keeper-set baseAPR, which the accounting projects on its own
     * (checked by the suite's Senior/Junior gain asserts). Settling at the unchanged price makes the
     * pending strategy deposits claimable, which the redemption step needs.
     */
    async distributeRewards (params: {
        assetsBefore?: bigint
        dt: number | string
        amount?: number
        apr?: number | bigint
    }) {
        const { strategy } = this.test.tranches;
        const { k3Vault } = await this.test.factory.ensureUnderlying();
        const vault = this.vault(k3Vault.address);

        const pending = await strategy.pendingAssets();
        $require.True(pending > 0n, `Expected pending USDe deposits before settlement`);

        await this.settleEpoch();

        // All strategy USDe deposits were requested in one epoch and are now claimable 1:1 in assets.
        $require.eq(await vault.maxDeposit(strategy.address), pending, `Settled deposits are not claimable`);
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

    /**
     * Called after a USDe redemption request. The withdrawal must already have claimed the
     * settled deposit epoch (deposit finalization); then the operator settles the redemption.
     */
    async finalizeUnderlyingUnstake () {
        const { strategy } = this.test.tranches;
        const { k3Vault } = await this.test.factory.ensureUnderlying();
        const vault = this.vault(k3Vault.address);

        $require.eq(await strategy.pendingAssets(), 0n, `Strategy did not finalize its settled deposits`);
        $require.eq(await vault.maxDeposit(strategy.address), 0n, `Strategy left claimable deposits in K3`);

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
     */
    private async settleEpoch () {
        const { k3Vault } = await this.test.factory.ensureUnderlying();
        const vault = this.vault(k3Vault.address);
        const operator = await this.getOperator();

        await this.settleFrozenEpoch();
        await vault.$receipt().closeEpoch(operator);
        await this.settleFrozenEpoch();
    }

    private async settleFrozenEpoch () {
        const { base, k3Vault } = await this.test.factory.ensureUnderlying();
        const vault = this.vault(k3Vault.address);
        // uint40 is typed as number in the binding but can come back as bigint at runtime.
        const epochId = Number(await vault.frozenEpochId());
        if (epochId === 0) {
            return;
        }
        const operator = await this.getOperator();
        const usde = new ERC20(base.address, this.test.client);
        const nav = await vault.totalAssets();

        // Redemptions pay at most nav + 1. Make sure the operator can cover them, then move its USDe
        // into the vault. The vault sends any surplus back to the operator during settlement.
        const operatorBalance = await usde.balanceOf(operator.address);
        if (operatorBalance < nav + 1n) {
            await $erc20.setBalanceAny(usde, operator, nav + 1n);
        }
        await usde.$receipt().transfer(operator, vault.address, await usde.balanceOf(operator.address));
        await vault.$receipt().settleEpoch(operator, epochId, nav);
    }

    private async getOperator () {
        const { k3Vault } = await this.test.factory.ensureUnderlying();
        const address = await this.vault(k3Vault.address).smartAccount();
        $require.True($address.isEmpty(address) === false, `K3 vault has no smartAccount`);
        await this.test.client.debug.setBalance(address, 10n ** 18n);
        return {
            address,
            type: 'impersonated'
        } as TEth.IAccount;
    }

    /** The market must deploy both tranches and DYSAccounting with conservative redemption pricing. */
    private async ensureConservativeRedemption () {
        const { jrtVault, srtVault, accounting } = this.test.tranches;
        $require.True(await jrtVault.useConservativeRedemptionPrice(), `jrt: useConservativeRedemptionPrice is off`);
        $require.True(await srtVault.useConservativeRedemptionPrice(), `srt: useConservativeRedemptionPrice is off`);
        $require.True(await (accounting as any as DYSAccounting).useConservativeRedemptionPrice(), `accounting: useConservativeRedemptionPrice is off`);

        // The deployment grants the keeper role (provider setters + onAprChanged) to the Safe worker.
        const worker = this.test.factory.accounts.safe.worker;
        if (worker != null) {
            const acm = await this.test.factory.ensureACM();
            const role = this.test.factory.ROLES.UPDATER_FEED_ROLE;
            $require.True(await acm.hasRole(role, worker.address), `Safe worker ${worker.address} lacks UPDATER_FEED_ROLE`);
        }
    }

    /**
     * Keeper flow: set the conservative and the UI base APR, then apply it with onAprChanged.
     * With baseAPR > 0 the deposits below enter at the projected price and the redemptions
     * are checked against the conservative (unprojected) previewRedeem.
     */
    private async setBaseAprs (baseApr: number, baseAprProjected: number) {
        const { accounting, feed } = this.test.tranches;
        const owner = this.test.factory.owner;
        const provider = new K3AprPairProvider(await feed.provider(), this.test.client);
        await this.test.factory.ensureRole('UPDATER_FEED_ROLE', owner.address);
        await provider.$receipt().setBaseAPR(owner, Math.round(baseApr * 1e12));
        await provider.$receipt().setBaseAPRProjected(owner, Math.round(baseAprProjected * 1e12));
        await accounting.$receipt().onAprChanged(owner);

        // int64 values are typed as number in the binding; compare as bigint.
        const accountingPair = await provider.getAprPair();
        const uiPair = await provider.getAprPairProjected();
        $require.eq(BigInt(accountingPair.aprBase), BigInt(Math.round(baseApr * 1e12)), `getAprPair must return baseAPR`);
        $require.eq(BigInt(uiPair.aprBase), BigInt(Math.round(baseAprProjected * 1e12)), `getAprPairProjected must return baseAPRProjected`);
    }

    private vault (address: TEth.Address) {
        return new MockK3Vault(address, this.test.client);
    }
}
