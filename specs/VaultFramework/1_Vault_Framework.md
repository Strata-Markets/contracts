# Strata Vault Framework

Strata Vault Framework provides modular infrastructure for on-chain vaults deployed by Strata. Each vault owner chooses how assets are invested, how gains and losses are shared, and how deposits and withdrawals are handled. This documentation explains the architecture and the configuration options available to owners.

## Contents

- [Ownership and configuration](#ownership-and-configuration)
- [The Vaults Module](#the-vaults-module)
- [Structured and standard Vaults Modules](#structured-and-standard-vaults-modules)
    - [Standard](#standard)
    - [Structured](#structured)
- [Automated and curated operation](#automated-and-curated-operation)
    - [Automated](#automated)
    - [Curated](#curated)
- [Deposits, withdrawals, and liquidity](#deposits-withdrawals-and-liquidity)
- [Valuation and vault economics](#valuation-and-vault-economics)
- [Further reading](#further-reading)

## Ownership and configuration

The **owner** is the person, organization, or governance system that controls the Vaults Modules. Strata provides the infrastructure, deploys the Vaults Modules, and assists owners with configuration. Each deployment has its own owner.

The owner selects the vault, accounting, and strategy components, configures the vault's terms, and assigns permissions to curators and other operators. The deployment's governance rules define who can change parameters, upgrade contracts, or use emergency controls, and which actions require a delay.

## The Vaults Module

A **Vaults Module** is a self-contained financial primitive that combines one or more vaults, accounting, and a strategy:

```text
Investors
    |
    v
Vault(s): ERC-4626 / optional ERC-7540 / multi-asset
    |
    v
Vaults Module controller
    |
    +-- Accounting: NAV, fees, and PnL allocation
    |
    +-- Strategy --> Yield source(s)
```

The controller coordinates the Vault(s), Accounting, and Strategy. The diagrams below show component connections; they do not imply that assets pass through Accounting.

Each component has a distinct responsibility:

- **Vaults** — handle deposits and withdrawals, issue shares, and track share ownership.
- **Accounting** — track and calculate net asset value (NAV) and allocate gains and losses to vault shareholders.
- **Strategy** — deploy capital into underlying yield sources, report its value, and provide assets for withdrawals.


Vaults Modules can be chained: the strategy of one module invests in the vault of another. Each module keeps its own vault, accounting, and strategy, allowing owners to build more complex financial products from these primitives:

```text
Module A
Vault(s) --> Controller --+--> Accounting
                          |
                          +--> Strategy
                                  |
    +-----------------------------+
    | invests in Module B
    v
Vault B --> Controller --+--> Accounting
                         |
                         +--> Strategy --> Yield source(s)
```

A strategy encapsulates the logic for interacting with its yield sources. It can also combine several sub-strategies behind a single interface, managing their capital allocation and reporting their combined NAV. This allows a Vaults Module to use multiple yield sources while its vaults and accounting interact with one strategy:

```text
Vault(s) --> Controller --+--> Accounting
                          |
                          +--> MultiStrategy
                                  |
                                  +-- Sub-strategy A --> Yield source A
                                  +-- Sub-strategy B --> Yield source B
                                  +-- Sub-strategy C --> Yield source C
```

## Structured and standard Vaults Modules

A Vaults Module can contain a single vault or multiple vaults sharing the same accounting and strategy. The owner chooses the capital structure:

### Standard

A standard Vaults Module has a single vault and one class of shares. Shareholders participate in the strategy's gains and losses in proportion to their holdings, after fees. The owner can use this setup by leaving Senior participation disabled.

```text
Single Vault --> Controller --+--> Accounting
                              |    One shareholder NAV
                              +--> Strategy --> Yield source(s)
```

### Structured

A structured Vaults Module has Senior and Junior vaults backed by the same strategy. Shared accounting allocates returns and losses between them according to the configured rules. Junior capital provides protection to Senior in exchange for a share of the yield. The extent of that protection depends on the configured rules and available capital.

```text
Senior Vault --+
               |
               +--> Controller --+--> Shared Accounting
               |                 |    Junior/Senior PnL allocation
Junior Vault --+                 |
                                 +--> Shared Strategy --> Yield source(s)
```

## Automated and curated operation

Both structured and standard Vaults Modules can use automated or curated strategies.

### Automated

The owner configures the module once, and it then follows the underlying strategy without curator intervention. Contracts handle deposits, redemptions, NAV updates, and yield accounting according to the configured rules and the underlying strategy's lifecycle. The yield source can be a third-party protocol or another Strata vault.

Automated operation does not require ongoing investment decisions or manual NAV reporting by a curator. Where a step needs a separate transaction, a keeper can execute it according to the same rules.

### Curated

The owner chooses a curator to manage the strategy within defined permissions. Depending on the setup, the curator may allocate capital, rebalance positions, report NAV, manage epochs, or settle withdrawal requests. Contracts handle the accounting and enforce the configured rules, while the curator performs the tasks that require active management.

## Deposits, withdrawals, and liquidity

The owner can choose synchronous ERC-4626 flows or asynchronous ERC-7540 flows for deposits, redemptions, or both. In an asynchronous flow, the investor submits a request that is settled later, when the resulting shares or assets become available to claim. These choices apply to both structured and standard modules, whether automated or curated.

Withdrawal timing depends on the underlying strategy and the vault's configured terms. Cooldowns can set a waiting period before redemption, while withdrawal queues allow requests to be settled as liquidity becomes available. The Vaults specification describes these flows and their pricing rules.

## Valuation and vault economics

Each Vaults Module has a **base asset**, used to measure NAV and share value. The module may also accept deposits or pay withdrawals in other assets, converting their values into base-asset terms for accounting.

The owner chooses how the module values its investments and updates NAV. Depending on the strategy, accounting may use live valuations or estimates between updates, then reconcile those estimates when new NAV is available. It allocates gains and losses according to the module's capital structure and configured rules.

The owner also configures fees, including how they are calculated, who receives them, and whether a portion remains in the vault for shareholders. Reported NAV measures the value of the investments; it does not mean that all assets are immediately available for withdrawal.

## Further reading

- [Vaults](2_Vaults.md): supported assets, deposits and withdrawals, pricing, cooldowns, and transaction fees.
- [Accounting](3.0_Accounting_Overview.md): NAV, projections, and reconciliation.
- [Tranching](3.1_Accounting_Structured.md): allocation of returns and losses, risk premiums, and reserves.
- [Insurance](3.2_Accounting_Insurance.md): external coverage and how it applies.
- [Valuation losses](3.3_Accounting_Valuation_Protection.md): asset valuation changes and related protection measures.
- [Strategy](4.0_Strategy_Overview.md): yield sources, integrations, and strategy responsibilities.
- [Multi-strategy](4.1_Strategy_MultiStrategy.md): combining sub-strategies and managing liquidity.
- [Curation](4.2_Strategy_Curated_NAV.md): tools and systems for curator-managed strategies.
- [Redemptions](5.0_Redemptions.md): share locks, protocol unstaking, curated queues, and coverage-based exit modes.

🏁
