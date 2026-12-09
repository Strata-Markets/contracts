# Vault(s)

A **Vault** is the investor-facing interface of a Vaults Module. Investors use it to deposit assets, receive shares, and redeem those shares for assets. The Vault forwards deposited assets to the Strategy and requests assets back for withdrawals, while coordinating with Accounting to calculate share values and record deposits and withdrawals.

## Contents

- [ERC-4626](#erc-4626)
- [Multi-Asset extension](#multi-asset-extension)
- [ERC-7540](#erc-7540)
- [Flows](#flows)
    - [Deposit](#deposit)
    - [Deposit pricing: Standard](#deposit-pricing-standard)
    - [Deposit pricing: Conservative](#deposit-pricing-conservative)
    - [Withdrawal](#withdrawal)
    - [Withdrawal pricing: Standard](#withdrawal-pricing-standard)
    - [Withdrawal pricing: Conservative](#withdrawal-pricing-conservative)
- [Fees](#fees)
- [Vault Deployment Configurations: Structured and Standard](#vault-deployment-configurations-structured-and-standard)

### ERC-4626

At its core, the Vault implements [ERC-4626](https://eips.ethereum.org/EIPS/eip-4626), providing the standard deposit, mint, withdraw, redeem, conversion, preview, and limit functions. Its base asset is the denomination used for asset accounting and share valuation.

### Multi-Asset extension

The Vault supports a Multi-Asset extension with overloaded ERC-4626 functions that accept an additional token parameter. Investors can deposit or withdraw supported tokens beyond the base asset, with corresponding conversion, preview, and limit functions. Accounting and share valuation remain denominated in the base asset.

### ERC-7540

If the strategy requires asynchronous settlement, the administrator can choose an [ERC-7540](https://eips.ethereum.org/EIPS/eip-7540) version of the Vault for deposits, redemptions, or both. Investors submit requests and claim the resulting shares or assets once those requests have been settled.


### Flows

#### Deposit

```text
                    +--> Accounting (update NAV and record deposit)
                    |
Investor --> Vault -+
  assets     |      |
             |      +--> Strategy (receive and invest assets)
             |
             +---------> Investor (receive vault shares)
```

The base assets provided by the user are being accounted in an Accounting contract.
The alternative assets are quoted by the strategy in base asset for Accounting purpose and are transfered to the Strategy as well.

##### ABI: standard ERC-4626 deposits

The following signatures describe the deposit interface implemented by [Tranche.sol](../../contracts/tranches/Tranche.sol). Amounts are raw token units. Standard calls use `asset()`, the Vault's base asset.

```solidity
function deposit(uint256 assets, address receiver) external returns (uint256 shares);
function mint(uint256 shares, address receiver) external returns (uint256 assets);
```

| Function | Fixed input | Return value |
| --- | --- | --- |
| `deposit` | Assets supplied by the caller | Shares minted to `receiver` |
| `mint` | Shares to mint to `receiver` | Assets supplied by the caller |

For both functions, the caller approves the Vault to transfer the input token. The Vault transfers assets from the caller and mints shares to `receiver`, which may be a different address.

```solidity
function maxDeposit(address receiver) external view returns (uint256 assets);
function maxMint(address receiver) external view returns (uint256 shares);

function previewDeposit(uint256 assets) external view returns (uint256 shares);
function previewMint(uint256 shares) external view returns (uint256 assets);
```

##### ABI: meta-token deposit overloads

The `token` argument selects a supported deposit token, including the base asset. Token amounts use that token's decimals; share amounts always use the Vault's share decimals. The Strategy converts token amounts into base-asset values for Accounting.

```solidity
function deposit(address token, uint256 tokenAmount, address receiver) external returns (uint256 shares);
function mint(address token, uint256 shares, address receiver) external returns (uint256 tokenAmount);
```

The same input and return conventions apply as above, with asset amounts denominated in `token` rather than the base asset.

The overloads below accept additional parameters defined in [ITranche.sol](../../contracts/tranches/interfaces/ITranche.sol):

```solidity
struct TDepositParams {
    bytes strategyOptions;
}

function deposit(
    address token,
    uint256 tokenAmount,
    address receiver,
    TDepositParams memory params
) external returns (uint256 shares);

function mint(
    address token,
    uint256 shares,
    address receiver,
    TDepositParams memory params
) external returns (uint256 tokenAmount);
```

`strategyOptions` contains strategy-specific encoded data; use empty bytes (`0x`) when no options are needed. Calls without `TDepositParams` pass empty strategy options. For ABI encoding, `TDepositParams` is a `(bytes)` tuple.

The base-asset entry points also accept these parameters without an explicit `token` argument:

```solidity
function deposit(
    uint256 assets,
    address receiver,
    TDepositParams memory params
) external returns (uint256 shares);

function mint(
    uint256 shares,
    address receiver,
    TDepositParams memory params
) external returns (uint256 assets);
```

##### ABI: meta-token deposit previews and limits

```solidity
function maxDeposit(
    address token,
    address receiver
) external view returns (uint256 tokenAmount);

function previewDeposit(
    address token,
    uint256 tokenAmount
) external view returns (uint256 shares);

function previewMint(
    address token,
    uint256 shares
) external view returns (uint256 tokenAmount);
```

Deposit and mint previews include the Strategy's deposit fee: `previewDeposit` returns the net shares for the supplied token amount, while `previewMint` returns the gross token amount required for the requested shares. Use `maxDeposit(token, receiver)` for the selected token's deposit limit. There is no token overload of `maxMint` in `Tranche.sol`.

#### Deposit pricing: Standard

Pricing follows the basic ERC-4626 relationship: `sharePrice = totalAssets / totalSupply`. Here, `totalAssets` is the value allocated to this Vault, denominated in the base asset, and `totalSupply` is its outstanding share supply.

The following flow shows how Accounting derives the Vault's `totalAssets`:

```text
Vault                       Accounting                      Strategy
  | -- Request totalAssets --> |                               |
  |                            | -- Request current NAV -----> |
  |                            | <------- NAV snapshot ------- |
  |                            |                               |
  |                            | Update accounting and accrue  |
  |                            | the Vault's profit or loss    |
  | <------ totalAssets ------ |                               |
```

Accounting uses the Strategy's current NAV snapshot to determine any profit or loss since the previous accounting update. It allocates that PnL to the Vault according to the configured accounting rules and returns the Vault's updated asset value for share pricing.

#### Deposit pricing: Conservative

The administrator can enable conservative pricing at deployment for a Vault whose Accounting and Strategy use an epoch-based structure. The constructor interface in [Tranche.sol](../../contracts/tranches/Tranche.sol) is:

```solidity
constructor(bool useConservativePrice_);
```

Setting `useConservativePrice_` to `true` enables conservative pricing; `false` uses the standard live valuation. The setting is stored as the immutable `useConservativePrice` flag, so it cannot be changed after deployment.

Within an epoch, the live valuation can differ from the settled epoch valuation. Conservative deposit pricing uses the higher of these two values for the Vault:

```text
depositableAssets = max(liveAssets, settledEpochAssets)
depositSharePrice = depositableAssets / totalSupply
```

The Vault exposes the asset valuation used for `deposit` and `mint` through:

```solidity
function totalAssetsDepositable() external view returns (uint256);
```

The result is denominated in the base asset. With conservative pricing enabled, it returns the higher of the live and settled epoch valuations; otherwise, it returns the same valuation as `totalAssets()`. The standard ERC-4626 `totalAssets()` remains action-agnostic and does not apply the conservative deposit adjustment.

This applies to both `deposit` and `mint`, including their meta-token overloads and previews. For a fixed deposit amount, the higher price produces fewer shares; for a fixed number of shares to mint, it requires more assets. This prevents new deposits from using the lower of the two valuations to obtain more shares at the expense of existing holders. If the valuations are equal, conservative and standard deposit pricing are the same.

The comparison uses the Vault's allocated asset values after Accounting has applied its PnL allocation rules. It changes the valuation used for deposits and mints, while Accounting continues to track the underlying NAV. See [Accounting](3.0_Accounting_Overview.md) for epoch projections and reconciliation.


#### Withdrawal

See [Redemptions](5.0_Redemptions.md) for cooldown and curated queue types, SharesCooldown interfaces, and coverage-based exit rules.

Investors withdraw assets by specifying an asset amount with `withdraw`, or redeem a fixed number of shares with `redeem`. The Vault calculates the corresponding shares or assets, applies the configured exit rules, and coordinates with Accounting and the Strategy. The receiver can receive the base asset or another supported token.

The flow below shows the two optional waiting stages. Dotted arrows represent calls and accounting updates; solid arrows represent share or asset transfers.

```text
User .. request ..> Vault
                     |
                     +-- shares --> [SharesCooldown: optional]
                     |                    |
                     | <.. finalize ......+
                     |
                     | Burn shares when redemption executes
                     +.. record withdrawal ..> Accounting
                     +.. request assets .....> Strategy
                                                  |
                                                  +-- assets --> User / receiver
                                                  |
                                                  +-- unstaking position -->
                                                      [UnstakingCooldown: optional]
                                                                  |
                                                                  +-- claim assets --> User / receiver
```

**Immediate withdrawal.** When no cooldown applies and the Strategy can provide liquidity, the Vault burns the shares, Accounting records the withdrawal, and the Strategy transfers assets to the receiver in the same transaction.

**SharesCooldown.** This waiting stage sits between the initial Vault request and the withdrawal through Accounting and the Strategy. The Vault transfers the requested shares into SharesCooldown instead of burning them. They remain outstanding and participate in the Vault's gains and losses while locked, subject to the configured fees. Once the request is eligible for finalization, SharesCooldown calls the Vault to redeem the shares. The Vault then burns the redeemed shares, Accounting records the withdrawal, and the Strategy provides the assets. The waiting period and finalization conditions depend on the configured terms and, where applicable, curator-managed settlement. Accounting can still refresh NAV when the initial request is made; it is the withdrawal settlement that is deferred.

**UnstakingCooldown.** This waiting stage sits between the Strategy and the receiver, after the Vault has burned the shares and Accounting has recorded the withdrawal. The Strategy initiates the underlying unstaking process, and the receiver claims the assets once they become available. The burned shares no longer participate in the Vault's gains and losses during this wait. The implementation uses [UnstakeCooldown.sol](../../contracts/tranches/base/cooldown/UnstakeCooldown.sol) for this stage where supported by the Strategy.

Both stages can apply to one withdrawal: shares first wait in SharesCooldown; finalization burns them and records the withdrawal, after which the Strategy may still require an unstaking period before paying the receiver.

##### ABI: standard ERC-4626 withdrawals

The following signatures describe the withdrawal interface implemented by [Tranche.sol](../../contracts/tranches/Tranche.sol). Standard calls use `asset()`, the Vault's base asset. Amounts are raw token or share units.

```solidity
function withdraw(
    uint256 assets,
    address receiver,
    address owner
) external returns (uint256 shares);

function redeem(
    uint256 shares,
    address receiver,
    address owner
) external returns (uint256 assets);
```

| Function | Fixed input | Return value |
| --- | --- | --- |
| `withdraw` | Assets requested for `receiver` | Shares required from `owner` |
| `redeem` | Shares supplied by `owner` | Assets calculated for `receiver` |

`owner` holds the shares, and `receiver` receives the assets. A caller acting for another owner needs a share allowance. These entry points follow the configured exit mode: their return values do not guarantee immediate payment. In SharesCooldown mode, the returned amount reflects the initial request; finalization prices the redeemed shares using the valuation and fees applicable at settlement.

```solidity
function maxWithdraw(address owner) external view returns (uint256 assets);
function maxRedeem(address owner) external view returns (uint256 shares);

function previewWithdraw(uint256 assets) external view returns (uint256 shares);
function previewRedeem(uint256 shares) external view returns (uint256 assets);
```

`maxWithdraw(owner)` and `maxRedeem(owner)` exclude Strategy token-route limits and can remain positive when a particular route is paused. Use the token-specific `maxWithdraw(token, owner)` below to check the selected route's capacity, including when `token` is the base asset.

##### ABI: meta-token withdrawal overloads

The `token` argument selects the supported output token. Asset amounts use that token's decimals; shares use the Vault's share decimals. Accounting continues to record the withdrawal in base-asset terms.

```solidity
function withdraw(
    address token,
    uint256 tokenAmount,
    address receiver,
    address owner
) external returns (uint256 shares);

function redeem(
    address token,
    uint256 shares,
    address receiver,
    address owner
) external returns (uint256 tokenAmount);
```

Additional overloads accept exit parameters and strategy-specific options defined in [ITranche.sol](../../contracts/tranches/interfaces/ITranche.sol):

```solidity
struct TRedemptionParams {
    IStrataCDO.TExitMode exitMode;
    uint256 exitFee;
    uint32 cooldownSeconds;
    bytes strategyOptions;
}

function withdraw(
    address token,
    uint256 tokenAmount,
    address receiver,
    address owner,
    TRedemptionParams memory params
) external returns (uint256 shares);

function redeem(
    address token,
    uint256 shares,
    address receiver,
    address owner,
    TRedemptionParams memory params
) external returns (uint256 tokenAmount);
```

`exitFee` and `cooldownSeconds` act as slippage guards for redemption terms. Exit settings can change between submitting a withdrawal or redemption transaction and its inclusion in a block. By supplying the expected fee and cooldown together with a non-Dynamic `exitMode`, the caller ensures that execution proceeds only under those terms. If the calculated mode, fee, or cooldown differs at execution, the transaction reverts with `RedemptionParamsMismatch`.

These are exact-match guards, not maximum tolerances: even a lower fee or shorter cooldown causes a mismatch. They protect the exit terms, not the share price or asset output. `exitFee` uses a scale of `1e18 = 100%`, and `cooldownSeconds` is measured in seconds.

Setting `exitMode` to `Dynamic` disables these equality checks and accepts the exit settings calculated at execution. Calls without parameters default to `Dynamic` and empty strategy options.

`strategyOptions` contains strategy-specific encoded data; use empty bytes (`0x`) when no options are needed.

For ABI encoding, `TRedemptionParams` is a `(uint8,uint256,uint32,bytes)` tuple. The exit-mode values are `Dynamic = 0`, `Fee = 1`, `AssetsLock = 2`, `SharesLock = 3`, and `ERC4626 = 4`.

Compatibility overloads accept the exit settings without strategy options:

```solidity
struct TRedemptionExitParams {
    IStrataCDO.TExitMode exitMode;
    uint256 exitFee;
    uint32 cooldownSeconds;
}

function withdraw(
    address token,
    uint256 tokenAmount,
    address receiver,
    address owner,
    TRedemptionExitParams memory params
) external returns (uint256 shares);

function redeem(
    address token,
    uint256 shares,
    address receiver,
    address owner,
    TRedemptionExitParams memory params
) external returns (uint256 tokenAmount);
```

`TRedemptionExitParams` is a `(uint8,uint256,uint32)` tuple. These overloads pass empty strategy options.

The base-asset entry points also accept the full parameter struct without an explicit `token` argument:

```solidity
function withdraw(
    uint256 assets,
    address receiver,
    address owner,
    TRedemptionParams memory params
) external returns (uint256 shares);

function redeem(
    uint256 shares,
    address receiver,
    address owner,
    TRedemptionParams memory params
) external returns (uint256 assets);
```

##### ABI: meta-token withdrawal previews and limits

```solidity
function maxWithdraw(
    address token,
    address owner
) external view returns (uint256 tokenAmount);

function previewWithdraw(
    address token,
    uint256 tokenAmount
) external view returns (uint256 shares);

function previewRedeem(
    address token,
    uint256 shares
) external view returns (uint256 tokenAmount);

function previewWithdraw(
    address token,
    uint256 tokenAmount,
    bytes memory options
) external view returns (uint256 shares);

function previewRedeem(
    address token,
    uint256 shares,
    bytes memory options
) external view returns (uint256 tokenAmount);
```

`previewWithdraw` quotes the gross shares required for the requested assets, while `previewRedeem` quotes the net assets for the supplied shares. Previews use public, owner-independent exit settings; execution calculates the settings for `owner`. The overloads with `options` include applicable strategy exit fees, except in SharesCooldown mode, where settlement fees are determined later. There is no token overload of `maxRedeem` in `Tranche.sol`.

#### Withdrawal pricing: Standard

Standard withdrawal pricing uses the same basic ERC-4626 relationship as deposits: `sharePrice = totalAssets / totalSupply`. Accounting derives the Vault's asset value from the Strategy's NAV and allocates any profit or loss according to its configured rules. `redeem` calculates assets from the supplied shares; `withdraw` calculates the shares required for the requested assets. Exit fees and rounding are applied when calculating the final amounts.

With SharesCooldown, the initial request locks shares rather than fixing the final asset payout. The shares are priced when they are redeemed during finalization. With UnstakingCooldown, redemption and the accounting withdrawal have already taken place before the wait for assets begins.

#### Withdrawal pricing: Conservative

The same immutable `useConservativePrice` configuration described for deposits also controls withdrawal pricing. When enabled for epoch-based Accounting and Strategy configurations, withdrawals use the lower of the Vault's live and settled epoch valuations:

```text
redeemableAssets = min(liveAssets, settledEpochAssets)
withdrawalSharePrice = redeemableAssets / totalSupply
```

The Vault exposes the asset valuation used for `withdraw` and `redeem` through:

```solidity
function totalAssetsRedeemable() external view returns (uint256);
```

The result is denominated in the base asset. With conservative pricing enabled, it returns the lower of the live and settled epoch valuations; otherwise, it returns the same valuation as `totalAssets()`. The standard ERC-4626 `totalAssets()` remains action-agnostic and does not apply the conservative redemption adjustment. This getter reports a pricing valuation, not the amount of assets immediately available for withdrawal.

For a fixed number of shares, `redeem` returns fewer assets at the lower price. For a fixed asset amount, `withdraw` requires more shares. This prevents withdrawals from using the higher of the two valuations to take excess value from the remaining holders. If the valuations are equal, conservative and standard withdrawal pricing are the same.

This applies to both `withdraw` and `redeem`, their meta-token overloads, and their previews. For shares held in SharesCooldown, the comparison is applied when those shares are redeemed during finalization. See [Accounting](3.0_Accounting_Overview.md) for epoch projections and reconciliation.


#### Fees

The administrator configures two aspects of redemption fees: **the fee charged to the exiting investor** and **the portion retained by the Vault versus accrued to the protocol reserve**. Fee rules are defined by the exit configuration and Strategy; retention is configured in Accounting.

##### Redemption fee configuration

| Component | Administrator configuration |
| --- | --- |
| **SharesCooldown** | Exit fees and share-lock periods for each Vault, based on coverage thresholds. A separate daily early-exit fee can apply when an investor finalizes before the lock expires. |
| **Strategy** | Additional fees for supported withdrawal options, such as a strategy-specific exit route. Available options and fee configuration depend on the Strategy. |
| **Default exit configuration** | A default fee per Vault in StrataCDO, used when the selected exit rules neither specify a fee nor require a share lock. |

A Strategy fee can be added to the applicable exit fee. This additional fee is queried when `strategyOptions` is nonempty and shares are being redeemed rather than placed into SharesCooldown. If shares are locked first, the Strategy fee is determined when they are redeemed at finalization. This fee is accrued through Accounting; it is not a direct payment of a fee charged by an underlying protocol.

For `redeem`, fees reduce the assets received for the supplied shares. For `withdraw`, they increase the shares required for the requested assets. SharesCooldown can collect fees by burning a portion of the investor's shares, including an early-exit fee based on the remaining lock period. `previewRedeem` and `previewWithdraw` follow the same fee treatment: `previewRedeem` returns the assets receivable after fees, while `previewWithdraw` returns the shares required including fees. These previews include the applicable public exit fees, with the owner-specific and settlement-time qualifications described above. Deposit and mint previews include the Strategy's deposit fee.

##### Fee retention in Accounting

Accounting determines how an accrued redemption fee is allocated:

- **Vault retention:** the retained portion remains in the Vault's asset value for the benefit of its remaining shareholders.
- **Protocol reserve:** the remainder is accrued to the reserve and excluded from the Vault's shareholder NAV.

The administrator can configure the retention separately for Senior and Junior Vaults. Under the configured split, 100% retention keeps the entire fee in the Vault; 0% retention allocates the entire fee to the protocol reserve. For example, with 70% retention, a fee worth 100 base-asset units leaves 70 in the Vault and accrues 30 to the reserve. Changing retention changes who benefits from the fee, not the amount charged to the exiting investor.

Accounting protection rules can override the configured split and retain fees in the Vault, for example during an open insurance claim or following a depeg or Junior depletion. See [Accounting](3.0_Accounting_Overview.md) for fee allocation and protection rules.


#### Vault Deployment Configurations: Structured and Standard

This document describes the interface and behavior of a single Vault. Depending on the underlying Accounting and Strategy configuration, the Vault can operate on its own within Vaults-as-a-Service (VaaS) infrastructure or as one of two Vaults within tranching infrastructure. In the tranching setup, the Senior and Junior Vaults share Accounting and a Strategy, with Accounting allocating gains and losses between them according to their respective terms.

🏁
