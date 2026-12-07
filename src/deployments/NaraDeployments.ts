import memd from 'memd';
import { AccessControlManager } from '@0xc/hardhat/AccessControlManager/AccessControlManager'
import { TEth } from 'dequanto/models/TEth'
import { $require } from 'dequanto/utils/$require'
import { NaraUSDPlusStrategy } from '@0xc/hardhat/NaraUSDPlusStrategy/NaraUSDPlusStrategy'
import { StrataCDO } from '@0xc/hardhat/StrataCDO/StrataCDO'
import { ERC20Cooldown } from '@0xc/hardhat/ERC20Cooldown/ERC20Cooldown'
import { UnstakeCooldown } from '@0xc/hardhat/UnstakeCooldown/UnstakeCooldown'
import { $address } from 'dequanto/utils/$address'
import { NaraUSDPlusCooldownRequestImpl } from '@0xc/hardhat/NaraUSDPlusCooldownRequestImpl/NaraUSDPlusCooldownRequestImpl';
import { $date } from 'dequanto/utils/$date';
import { NaraUSDPlusAprPairProvider } from '@0xc/hardhat/NaraUSDPlusAprPairProvider/NaraUSDPlusAprPairProvider';
import { Constructor } from 'dequanto/utils/types';
import { Addresses } from '@s/constants';
import { MockNaraUSDPlus } from '@0xc/hardhat/MockNaraUSDPlus/MockNaraUSDPlus';
import { MockStakedUSDe } from '@0xc/hardhat/MockStakedUSDe/MockStakedUSDe';
import { MockUSDe } from '@0xc/hardhat/MockUSDe/MockUSDe';
import { TrancheDepositor } from '@0xc/hardhat/TrancheDepositor/TrancheDepositor';
import { DeploymentsBase, IDeploymentsBaseParams } from './DeploymentsBase';
import { NaraUSDSwapAdapter } from '@0xc/hardhat/NaraUSDSwapAdapter/NaraUSDSwapAdapter';
import { LensPriceFeed } from '@0xc/hardhat/LensPriceFeed/LensPriceFeed';
import { IStrategy } from '@0xc/hardhat/IStrategy/IStrategy';
import { SUSDeAprPairProvider } from '@0xc/hardhat/sUSDeAprPairProvider/sUSDeAprPairProvider';
import { IBeaconProxy } from 'dequanto/contracts/deploy/proxy/ProxyDeployment';
import { MockERC20 } from '@0xc/hardhat/MockERC20/MockERC20';


type TUnderlyingTokens = {
    naraUSD: MockERC20
    naraUSDPlus: MockNaraUSDPlus
    sUSDe: MockStakedUSDe
    USDe: MockUSDe
}

export class NaraDeployments extends DeploymentsBase<{
    Tokens: TUnderlyingTokens
    Strategy: NaraUSDPlusStrategy
}> {

    constructor(params: IDeploymentsBaseParams) {
        super({
            cdo: 'nara',
            ...params
        })
    }

    async ensureFeedProvider() {
        let { naraUSDPlus } = await this.ensureUnderlying()
        const { contract: naraUSDPlusAprPairProvider } = await this.ds.ensure(NaraUSDPlusAprPairProvider, {
            arguments: [
                naraUSDPlus.address,
            ]
        });
        return {
            provider: naraUSDPlusAprPairProvider as any as InstanceType<typeof SUSDeAprPairProvider>
        };
    }

    @memd.deco.memoize({ perInstance: true })
    async ensureUnderlying(): Promise<{
        base: MockUSDe
        naraUSD: MockERC20
        naraUSDPlus: MockNaraUSDPlus
    }> {
        let network = this.ds.client.network;
        if (network === 'hardhat') {
            let naraUSD = await this.ds.ensureContract(MockERC20, {
                arguments: [
                    "mNaraUSD", 18
                ]
            });
            let naraUSDPlus = await this.ds.ensureContract(MockNaraUSDPlus, {
                arguments: [
                    naraUSD.address,
                    this.owner.address,
                ]
            });


            await naraUSDPlus.$receipt().setCooldownDuration(this.owner, $date.parseTimespan('1week', { get: 's' }));
            return {
                base: naraUSD as any,
                naraUSD,
                naraUSDPlus,
            };
        }

        const create = <T>(Ctor: Constructor<T>, symbol: string): T => {
            let address = $require.Address(this.platform.Tokens[symbol].address);
            let contract = new Ctor(address, this.ds.client);
            return contract;
        };

        return {
            base: create(MockERC20, 'NaraUSD') as any,
            naraUSD: create(MockERC20, 'NaraUSD'),
            naraUSDPlus: create(MockNaraUSDPlus, 'NaraUSDPlus'),
        };

    }

    async ensureUnstakeImplemenetations(): Promise<{ token: TEth.Address; impl: IBeaconProxy }[]> {
        let { naraUSDPlus } = await this.ensureUnderlying();
        const { contractBeaconProxy: naraUSDPlusCooldownRequestImpl } = await this.ds.ensureWithBeacon(NaraUSDPlusCooldownRequestImpl, {
            id: this.getContractId('NaraUSDPlusCooldownRequestBeacon'),
            arguments: [naraUSDPlus.address],
            initialize: [$address.ZERO, $address.ZERO]
        });

        return [
            { token: naraUSDPlus.address, impl: naraUSDPlusCooldownRequestImpl }
        ]
    }
    protected async ensureStrategy(
        cdo: StrataCDO,
        acm: AccessControlManager,
        erc20Cooldown: ERC20Cooldown,
        unstakeCooldown: UnstakeCooldown,
    ): Promise<{ strategy: NaraUSDPlusStrategy; }> {
        const { naraUSDPlus } = await this.ensureUnderlying();
        const { contract: strategy } = await this.ds.ensureWithProxy(NaraUSDPlusStrategy, {
            id: this.getContractId('NaraUSDPlusStrategy'),
            arguments: [
                naraUSDPlus.address
            ],
            initialize: [
                this.owner.address,
                acm.address,
                cdo.address,
                erc20Cooldown.address,
                unstakeCooldown.address
            ]
        });
        return { strategy }
    }
    async configureCooldowns(strategy: IStrategy): Promise<void> {

    }
    async configureDepositor(depositor: TrancheDepositor) {
        let { naraUSD } = await this.ensureUnderlying();
        let { cdo, jrtVault } = await this.ensureCDO();

        let status = await depositor.tranches(jrtVault.address, naraUSD.address);
        if (status == false) {
            await depositor.$receipt().addCdo(this.owner, cdo.address);
        }

        let { contract: swapAdapter } = await this.ds.ensure(NaraUSDSwapAdapter, {
            id: this.getContractId('NaraUSDSwapAdapter'),
            arguments: [
                Addresses.eth.NaraUSD,
            ]
        });

        const TOKENS = [
            Addresses.eth.USDC,
            Addresses.eth.USDT,
        ];

        await this.ds.configure(swapAdapter, {
            shouldUpdate: async () => {
                let result = await depositor.trancheAutoSwaps(jrtVault.address, TOKENS[0]);
                return $address.isEmpty(result.router);
            },
            updater: async () => {
                for (let token of TOKENS) {
                    await depositor.$receipt().addCdoAutoSwap(this.owner, cdo.address, token, {
                        router: swapAdapter.address,
                        minimumReturnPercentage: 0,
                        fee: 0,
                    });
                }
            }
        });

        return depositor;
    }

    async ensureLenses() {
        const { lens } = await super.ensureLenses();
        const { naraUSD } = await this.ensureUnderlying();

        const { contract: naraUSDPriceFeed } = await this.ds.ensure(LensPriceFeed, {
            id: this.getContractId(`LensPriceFeed`),
            arguments: [this.owner.address],
        });

        await this.ds.configure(lens, {
            title: 'Price Feed for NaraUSD',
            shouldUpdate: async () => false === $address.eq(naraUSDPriceFeed.address, await lens.priceFeeds(naraUSD.address)),
            updater: async () => {
                const owner = await this.getAccountOwner(lens.address);
                await lens.$receipt().setPriceFeed(owner, naraUSD.address, naraUSDPriceFeed.address);
            }
        });

        return { lens };
    }
}
