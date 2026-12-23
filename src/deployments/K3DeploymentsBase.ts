import memd from 'memd';
import { AccessControlManager } from '@0xc/hardhat/AccessControlManager/AccessControlManager';
import { TEth } from 'dequanto/models/TEth';
import { $require } from 'dequanto/utils/$require';
import { StrataCDO } from '@0xc/hardhat/StrataCDO/StrataCDO';
import { ERC20Cooldown } from '@0xc/hardhat/ERC20Cooldown/ERC20Cooldown';
import { UnstakeCooldown } from '@0xc/hardhat/UnstakeCooldown/UnstakeCooldown';
import { $address } from 'dequanto/utils/$address';
import { MockUSDe } from '@0xc/hardhat/MockUSDe/MockUSDe';
import { TrancheDepositor } from '@0xc/hardhat/TrancheDepositor/TrancheDepositor';
import { DeploymentsBase, IDeploymentsBaseParams } from './DeploymentsBase';
import { IStrategy } from '@0xc/hardhat/IStrategy/IStrategy';
import { IBeaconProxy } from 'dequanto/contracts/deploy/proxy/ProxyDeployment';
import { MockERC20 } from '@0xc/hardhat/MockERC20/MockERC20';
import { K3Strategy } from '@0xc/hardhat/K3Strategy/K3Strategy';
import { K3AprPairProvider } from '@0xc/hardhat/K3AprPairProvider/K3AprPairProvider';
import { K3CooldownRequestImpl } from '@0xc/hardhat/K3CooldownRequestImpl/K3CooldownRequestImpl';
import { IK3Vault } from '@0xc/hardhat/IK3Vault/IK3Vault';
import { MockK3Vault } from '@0xc/hardhat/MockK3Vault/MockK3Vault';
import { Tranche } from '@0xc/hardhat/Tranche/Tranche';
import { MockStakedUSDe } from '@0xc/hardhat/MockStakedUSDe/MockStakedUSDe';
import { K3AprPairProviderZero } from '@0xc/hardhat/K3AprPairProviderZero/K3AprPairProviderZero';

type TUnderlyingTokens = {
    k3Vault: IK3Vault
}

export class K3DeploymentsBase extends DeploymentsBase<{
    Tokens: TUnderlyingTokens
    Strategy: K3Strategy
}> {
    constructor(params: IDeploymentsBaseParams) {
        super({
            cdo: 'k3usde',
            ...params,
        });
        // Patch the resolved config (Tranches.k3usde + overrides) instead of passing ContractVersions
        // to super: its 1-level merge would replace K3Tranche's accountingOptions, dropping flags
        // such as useConservativeRedemptionPrice.
        const versions = this.cdoInfo.ContractVersions;
        this.cdoInfo.ContractVersions = {
            ...versions,
            accounting: 'dys',
            accountingOptions: {
                ...versions?.accountingOptions,
                useNavAtReconciliation: true,
            },
        };
    }

    async ensureFeedProvider() {
        const acm = await this.ensureACM();
        const { sUSDe } = await this.ensureUnderlying();
        // Base APRs start at 0; the keeper sets them via setBaseAPR / setBaseAPRProjected.
        let { contract: provider } = await this.ds.ensure(K3AprPairProvider, {
            arguments: [
                acm.address,
                sUSDe.address,
                0.015e12,
            ],
        });
        if (this.accounts.safe.worker) {
            await this.ensureRole(
                this.ROLES.UPDATER_FEED_ROLE,
                this.accounts.safe.worker.address
            );
        }
        return { provider };
    }

    @memd.deco.memoize({ perInstance: true })
    async ensureUnderlying(): Promise<{
        base: MockUSDe
        sUSDe: MockStakedUSDe
    } & TUnderlyingTokens> {
        if (this.ds.client.network === 'hardhat') {
            let base = await this.ds.ensureContract(MockERC20, {
                arguments: ['USDe', 18],
            });
            let sUSDe = await this.ds.ensureContract(MockStakedUSDe, {
                arguments: [
                    base.address,
                    this.owner.address,
                    this.owner.address,
                ]
            });

            let { contract: k3Vault } = await this.ds.ensureWithProxy(MockK3Vault, {
                initialize: [base.address, this.owner.address],
            });
            return {
                base: base as any,
                sUSDe,
                k3Vault: new IK3Vault(k3Vault.address, this.ds.client),
            };
        }

        let baseAddress = $require.Address(this.platform.Tokens.USDe.address);
        let vaultAddress = $require.Address(this.platform.Tokens.k3USDe.address);
        let sUSDeAddress = $require.Address(this.platform.Tokens.sUSDe.address);
        return {
            base: new MockUSDe(baseAddress, this.ds.client),
            sUSDe: new MockStakedUSDe(sUSDeAddress, this.ds.client),
            k3Vault: new IK3Vault(vaultAddress, this.ds.client),
        };
    }

    /** The K3 exit handler needs the strategy address, so it's set in `ensureStrategy`. */
    async ensureUnstakeImplemenetations(): Promise<{ token: TEth.Address; impl: IBeaconProxy }[]> {
        return [];
    }

    protected async ensureExitHandler(strategy: K3Strategy, unstakeCooldown: UnstakeCooldown): Promise<IBeaconProxy> {
        let { k3Vault } = await this.ensureUnderlying();
        let { contractBeaconProxy: handler } = await this.ds.ensureWithBeacon(K3CooldownRequestImpl, {
            id: this.getContractId('K3CooldownRequestBeacon'),
            arguments: [k3Vault.address, strategy.address],
            initialize: [$address.ZERO, $address.ZERO],
        });
        await this.ds.configure(unstakeCooldown, {
            shouldUpdate: async () => $address.eq(await unstakeCooldown.implementations(k3Vault.address), handler.address) === false,
            updater: async () => {
                await unstakeCooldown.$receipt().setImplementations(this.owner, [k3Vault.address], [handler.address]);
            }
        });
        return handler;
    }

    protected async ensureStrategy(
        cdo: StrataCDO,
        acm: AccessControlManager,
        erc20Cooldown: ERC20Cooldown,
        unstakeCooldown: UnstakeCooldown,
    ): Promise<{ strategy: K3Strategy }> {
        let { k3Vault } = await this.ensureUnderlying();
        let { contract: strategy } = await this.ds.ensureWithProxy(K3Strategy, {
            arguments: [k3Vault.address],
            initialize: [
                this.owner.address,
                acm.address,
                cdo.address,
                erc20Cooldown.address,
                unstakeCooldown.address,
            ],
        });
        await this.ensureExitHandler(strategy, unstakeCooldown);
        return { strategy };
    }

    async configureCooldowns(strategy: IStrategy): Promise<void> {
    }

    async configureDepositor(depositor: TrancheDepositor) {
        let { base } = await this.ensureUnderlying();
        let cdo = await this.get(StrataCDO);
        let jrtVault = await this.get(Tranche, { id: 'Jrt' });

        let status = await depositor.tranches(jrtVault.address, base.address);
        if (status === false) {
            await depositor.$receipt().addCdo(this.owner, cdo.address);
        }
        return depositor;
    }
}
