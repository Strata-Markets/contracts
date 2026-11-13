---
SIP: 10
Title: MTM Projection Accounting
Author: Strata Protocol Contributors
Status: Draft
Type: Protocol
Replaces: SIP-09
Created: 2026-09-03
---

# SIP-10: MTM Projection Accounting

## 1. Abstract

This specification defines `MTMAccounting`, a Dynamic Yield Split accounting variant where intra-epoch projection is driven by strategy-reported mark-to-market NAV instead of expected APR accrual.

The accounting layer MUST distinguish:

- **Epoch NAV**: the latest settled NAV available for reconciliation.
- **MTM NAV**: the latest live mark-to-market NAV available during the open epoch.
- **Epoch Price**: tranche share price derived from settled tranche NAV.
- **MTM Price**: tranche share price derived from live MTM-projected tranche NAV.

When conservative pricing is enabled, deposits MUST use the worse entry price for the depositor:

```text
deposit price = max(Epoch Price, MTM Price)
```

Redemptions MUST use the worse exit price for the redeemer:

```text
redemption price = min(Epoch Price, MTM Price)
```

This prevents deposits from minting at stale low prices during MTM gains and prevents redemptions from exiting at stale high prices during MTM losses.

---

## 2. Supersession

This SIP replaces SIP-09. SIP-09 specified only conservative redemption pricing for `DYSAccounting`, where live tranche NAV was produced by APR-indexed projection and redemptions used settled NAV to make unreconciled projected gains non-withdrawable.

`MTMAccounting` generalizes that rule for MTM-based projection. It introduces both Epoch Price and MTM Price for each tranche, and applies conservative pricing symmetrically:

- deposits and mints use `max(Epoch Price, MTM Price)`,
- withdrawals and redemptions use `min(Epoch Price, MTM Price)`.

Therefore SIP-10 is the active specification for conservative tranche pricing when MTM projection is enabled. SIP-09 remains historical context for the settled-redemption rule used with APR-projected DYS accounting.

---

## 3. Motivation

APR-indexed projection assumes smooth yield accrual between oracle updates. That works for predictable yield strategies, but it is not accurate for strategies whose economic value changes through a live market price before the next settled NAV checkpoint.

`MTMAccounting` keeps the existing DYS true-up model but replaces the intra-epoch projection source:

- DYS projection estimates NAV using expected APR.
- MTM projection estimates NAV using the strategy's current MTM NAV.
- Settled NAV still controls reconciliation and final realized accounting.

The result is a live tranche price that reacts to strategy MTM movements while preserving epoch-based settlement and reconciliation.

---

## 4. Terminology

- **`navT0`**: Stored total settled NAV from the previous accounting state.
- **`navT1`**: Strategy-reported settled NAV for the next reconciliation point.
- **`navT1Timestamp`**: Timestamp represented by `navT1`.
- **`navMTM`**: Strategy-reported live mark-to-market NAV.
- **`navMTMTimestamp`**: Timestamp represented by `navMTM`.
- **Live NAV**: Tranche NAV returned by `totalAssets()` after applying projection, including MTM projection when enabled.
- **Settled NAV**: Tranche NAV returned by `totalAssetsSettled()`, excluding unrealized MTM projection.
- **Depositable NAV**: Tranche NAV used by deposit and mint previews.
- **Redeemable NAV**: Tranche NAV used by withdraw and redeem previews.

---

## 5. Strategy Snapshot Interface

Strategies MUST expose both settled and MTM NAV through `totalAssetsSnapshot(latestNav, timestamp)`:

```solidity
function totalAssetsSnapshot(
    uint256 latestNav,
    uint256 timestamp
) external view returns (
    uint256 navT1,
    uint256 navT1Timestamp,
    uint256 navMTM,
    uint256 navMTMTimestamp
);
```

The default strategy implementation derives:

```text
navMTM     = totalAssets()
navMTMTimestamp = block.timestamp
navT1      = totalAssets(latestNav, timestamp)
if (timestamp >= navMTMTimestamp) {
    navT1 = navMTM
}
navT1Timestamp  = navMTM != navT1 ? timestamp : navMTMTimestamp
```

When the supplied accounting anchor is at or after the current block timestamp, both observations use fresh NAV. This makes same-block gains and losses reconcilable rather than hiding them behind the previous settled value.

This default is for strategies that return either the supplied accounting NAV or fresh NAV. A strategy with independently finalized epochs MUST override it to report the actual settled observation time; it must not assign the old accounting anchor to a newly finalized historical NAV.

The strategy is responsible for notifying accounting about both:

- settled NAV, used for reconciliation, and
- MTM NAV, used for live projection during the open epoch.

Snapshot validity requirements:

- `navMTMTimestamp` MUST be greater than or equal to `navT1Timestamp`.
- If `navMTMTimestamp == navT1Timestamp`, then `navMTM` MUST equal `navT1`.
- The accounting timestamp MUST NOT move backwards before `lastAccrual`.

Invalid snapshots MUST revert with `InvalidAssetsSnapshot`.

---

## 6. MTMAccounting

`MTMAccounting` SHOULD preserve the DYS accounting model:

- asset-time tracking,
- Senior true-up at reconciliation,
- Senior floor support,
- benchmark projection mode,
- rate-based reconciliation mode,
- valuation loss handling,
- reserve fee and high-watermark handling,
- Junior/Senior flow accounting.

It introduces `useMTMProjection`:

```text
useMTMProjection = true  -> projection uses navMTM
useMTMProjection = false -> projection uses APR-indexed DYS projection
```

It also introduces `useConservativePrice`, which controls whether tranche ERC4626 previews use depositable/redeemable NAV or regular live NAV.

---

## 7. View Methods

The accounting contract MUST expose:

```solidity
function totalAssets()
    external
    view
    returns (
        uint256 jrtNavLive,
        uint256 srtNavLive,
        uint256 reserveNavLive
    );

function totalAssetsSettled()
    external
    view
    returns (
        uint256 jrtNavSettled,
        uint256 srtNavSettled,
        uint256 reserveNavSettled
    );

function totalAssetsLiveAndSettled()
    external
    view
    returns (
        uint256 jrtNavLive,
        uint256 srtNavLive,
        uint256 jrtNavSettled,
        uint256 srtNavSettled
    );
```

`StrataCDO` MUST expose per-tranche pricing NAVs:

```text
totalAssetsDepositable(JRT) = max(jrtNavLive, jrtNavSettled)
totalAssetsDepositable(SRT) = max(srtNavLive, srtNavSettled)

totalAssetsRedeemable(JRT) = min(jrtNavLive, jrtNavSettled)
totalAssetsRedeemable(SRT) = min(srtNavLive, srtNavSettled)
```

`Tranche` MUST use these NAVs for ERC4626 conversions when `useConservativePrice` is enabled:

- `previewDeposit()` and `previewMint()` use depositable NAV.
- `quoteDeposit()` and `quoteMint()` use depositable NAV.
- `previewRedeem()` and `previewWithdraw()` use redeemable NAV.
- `quoteRedeem()` and `quoteWithdraw()` use redeemable NAV.
- `maxMint()` uses `previewDeposit(maxDeposit)`.
- `maxRedeem()` caps shares using redeemable NAV.
- withdrawal fee accounting uses redeemable NAV.

When `useConservativePrice` is disabled, the tranche MAY use regular live NAV for both deposits and redemptions.

---

## 8. Accounting Algorithm

On `updateAccounting()`, `MTMAccounting` MUST read:

```text
(navT1, navT1Timestamp, navMTM, navMTMTimestamp) = cdo.totalStrategyAssetsSnapshot(nav, navAnchor)
```

The anchor follows the configured accounting mode:

```text
navAnchor = useNavAtReconciliation ? lastReconciliation : navTimestamp
```

`useMTMProjection` requires `useNavAtReconciliation`, so MTM projection markets always use `lastReconciliation`. APR-projection markets may use either supported anchor mode.

The accounting path is:

1. Validate the snapshot.
2. Determine reconciliation:
   ```text
   isReconciliation = navT1 != navT0
   ```
3. Select the accounting timestamp:
   ```text
   hasMTMAfterReconciliation = isReconciliation && navMTMTimestamp > navT1Timestamp
   timestamp = hasMTMAfterReconciliation ? navT1Timestamp : block.timestamp
   ```
   Snapshot validation MUST check this effective timestamp against `lastAccrual`. A newer snapshot timestamp alone does not trigger reconciliation when settled NAV is unchanged.
4. If reconciliation occurs, accrue and reconcile at the selected timestamp. Otherwise, apply the configured projection: MTM allocation using `navMTM` when `useMTMProjection` is enabled, or APR-indexed DYS projection when it is disabled.
5. If `hasMTMAfterReconciliation`, run a second pass from the newly reconciled state through `block.timestamp`. The second pass uses the same mode dispatch: MTM projection when enabled, otherwise APR projection. `navMTMTimestamp` identifies the live observation; it does not replace `block.timestamp` as the second pass's accrual endpoint.

Live NAV previews that simulate both passes MUST carry the first pass's resulting balances and refreshed checkpoints into the second pass, including asset-time resets, projection and benchmark state, applicable target indexes, rate checkpoints, fee state and floor state. They must not reuse the pre-reconciliation checkpoints.

Reconciliation MUST update stored settled state:

- `nav`,
- `navTimestamp`,
- `jrtBaseNav`,
- `jrtNavProjected`,
- `srtBaseNav`,
- `reserveNav`,
- `lastReconciliation`,
- fee high-water mark,
- floor window state when the floor window rolls over.

Projection MUST NOT realize MTM reserve fees into `reserveNav` before reconciliation.

---

## 9. MTM Projection Formula

During an open epoch, when `navT1 == navT0` and `useMTMProjection == true`, the system SHOULD run the reconciliation allocation formula against `navMTM`, but treat the result as projection.

Conceptually:

```text
mtmPnL = navMTM - navT0
srtProjected = seniorAllocation(mtmPnL, assetTime, riskPremium, floor, benchmark)
jrtProjected = navMTM - srtProjected - projectedReserveFee
```

Where:

- Senior gain is based on DYS exposure through asset-time.
- The allocation risk premium uses tranche NAVs after unwinding projection, so an MTM split cannot change its own premium on the next checkpoint. APR updates still use the current tranche ratio.
- Senior projected PnL MUST be tracked as the current embedded projection, not accumulated repeatedly across multiple MTM updates.
- Junior projected NAV absorbs MTM losses first unless the Senior floor or benchmark rules require Senior support.
- Settled tranche NAVs MUST remain based on `navT0` until reconciliation.

MTM projection reuses reconciliation allocation but MUST keep:

```text
reserveNavT1 = reserveNavT0
```

Projected reserve fees MAY affect live projected tranche NAV, but they MUST become settled reserve NAV only after reconciliation.

When Senior MTM projection increases Senior NAV, the projected Senior movement is reflected against Junior real NAV for the purpose of settled/live split calculations. When Senior MTM projection decreases Senior NAV, the inverse adjustment is applied.

---

## 10. Deposits And Redemptions During MTM Epochs

Deposits and redemptions MUST first update accounting so share conversions use the current live and settled prices.

With conservative pricing enabled:

- Deposits and mints use `max(Epoch Price, MTM Price)`.
- Withdrawals and redeems use `min(Epoch Price, MTM Price)`.
- User flows MUST update settled NAV by the actual asset amount in or out.
- Pure MTM changes MUST NOT change settled NAV.

This means an MTM gain does not let new depositors mint at the older cheaper epoch price, and an MTM loss does not let redeemers withdraw against the older richer epoch price.

With conservative pricing disabled, users interact against live projected NAV. Any paid-out Senior projection MUST be tracked so reconciliation can unwind projected PnL before applying realized PnL.

### 10.1 Live losses during a valuation loss

During a valuation loss (`valuationPrice < 1e18`), a live MTM loss can consume Junior backing already pledged to Senior's valuation protection. The resulting additional insurance protection can be recognized only when the loss reconciles. While that loss remains projected, Senior redemptions use the lower live value, including under conservative pricing (`min(settled, live)`). An existing insurance claim is not required for this timing difference.

This is an accepted allocation policy: Senior holders who exit before reconciliation bear the uncovered live loss in their redemption price and receive no later reimbursement. Holders who remain may receive additional protection at reconciliation, subject to insurance capacity and funding. The protocol does not promise the same protection for an exit before reconciliation as for a holder who remains. This policy concerns the additional shortfall caused by live losses; it does not defer all insurance claim updates until reconciliation.

For example, at a valuation price of $0.40, a live loss can reduce Senior's effective NAV from 2,500 to 2,400 base assets. A 10% holder exits for 240 rather than 250 base assets. If sufficient insurance is available when the loss reconciles, the remaining 90% can be restored to 2,250. The exiter's 10-base-asset shortfall is permanent. A shorter epoch limits the exposure window, not the percentage loss.

After a valuation loss, the operator assesses market conditions and MAY set the strategy's epoch duration to zero to remove this open-MTM interval. A strategy offering this mode MUST expose each fresh NAV as both `navT1` and `navMTM`, with consistent observation timestamps, rather than suppressing the loss by repeating an old settled NAV. Every newly reported NAV change then reconciles when accounting next updates; unchanged NAV need not trigger reconciliation. This mode does not change the immutable `useMTMProjection` flag, and setting zero alone is insufficient unless the strategy implements these snapshot semantics, including consistent same-block behavior.

An epoch-based strategy can select the settled snapshot with:

```solidity
bool settleNow = epochDuration == 0 || block.timestamp - lastReconciliation >= epochDuration;
navT1 = settleNow ? freshNav : accountingNav;
navT1Time = settleNow ? block.timestamp : lastReconciliation;
navMTM = freshNav;
navMTMTime = block.timestamp;
```

The open-epoch branch must also keep same-timestamp snapshots consistent. The explicit zero-duration branch must take priority, including when accounting already checkpointed in the same block. Use elapsed time, not modulo. `test/PoC/Cyfrin/ZeroEpochDepegSettlement.t.sol` demonstrates the 24-hour boundary, immediate same-block reconciliation, coverage funding and a real Senior redemption through the CDO and insurance vault; strategy NAV and insurance capacity are mocked.

Before reopening redemptions under this mode, the operator SHOULD checkpoint the fresh NAV and ensure newly requested coverage is funded. Epoch expiry or a zero duration does not schedule an accounting transaction. If the operator retains a nonzero epoch and permits redemptions, the lower pre-reconciliation payout described above remains accepted.

---

### 10.2 Senior exit losses and subsequent recovery

A Senior redemption during a temporary MTM dip finalizes the exiting shares' loss after matching any purchased loss projection. The finalized portion is removed from Senior's recoverable projection. If the underlying subsequently recovers, that portion benefits Junior as residual capital rather than increasing the recovery entitlement of remaining Seniors. Junior continues to bear residual downside risk; this allocation is an accepted economic benefit of that role. Remaining Seniors retain their own entitlement under the normal waterfall.

This rule applies at par as well as during a depeg, and with either pricing mode. It does not promise a recovery or a fixed Junior gain: persistent losses, benchmark entitlement, fees and insurance remain subject to the normal accounting rules. Redemption fees are separate and follow their configured retention rates.

For example, assume zero fees and benchmark, 1,000 assets and 1,000 shares in each tranche, and a temporary strategy loss of 20 allocated as 5 to Senior and 15 to Junior. Redeeming 500 Senior shares pays 497.5 and finalizes 2.5 of Senior loss. If the strategy fully recovers, with zero epoch PnL after adjusting for the withdrawal, the remaining Senior NAV is 500 over 500 shares (PPS 1.00), while Junior NAV is 1,002.5 over 1,000 shares (PPS 1.0025). The redeemed shares receive no later reimbursement.

Junior exits do not transfer their subsequent recovery to Senior. In the same example, redeeming 500 Junior shares pays 492.5. On full recovery, Senior returns to 1,000 and the remaining Junior NAV is 507.5 over 500 shares (PPS 1.015). The two tranches intentionally have different recovery allocation: Senior has its waterfall entitlement, while Junior receives the residual.

### 10.3 Deposit pricing and order-dependent round trips

With conservative pricing enabled, deposits use the higher of settled and live NAV. During a dip below settled NAV, this prevents new shares from being minted at the discounted live price and sharing the existing holders' recovery on that basis. It does not reverse a loss already finalized by a redemption.

With conservative pricing disabled, deposits use live NAV. A deposit during a dip does not dilute the current live PPS, but the new shares participate in subsequent recovery alongside existing shares. Full underlying recovery therefore does not guarantee restoration of the historical PPS. This is an accepted trade-off of live pricing. The protocol intends to enable conservative pricing in its markets; non-conservative pricing remains available for markets that explicitly choose these economics.

An exit followed by a deposit is not treated as a reversal of the exit. Purchased gains and losses are matched separately, but a later loss-buying deposit does not restore previously finalized Senior losses. Consequently, deposit-first and redemption-first round trips can have different outcomes, even within the same transaction. This order dependence is explicitly accepted, including when ordinary exits and entries are made by different users.

In the Senior example above, a live-priced deposit of 497.5 followed immediately by redemption leaves Senior and Junior at 1,000 each after recovery. Redeeming 500 original Senior shares first and redepositing the 497.5 proceeds instead leaves Senior at 997.5 and Junior at 1,002.5. The intervening checkpoint results in approximately 1,000.025127 Senior shares, so Senior PPS ends near 0.997475. Conservative re-entry instead mints 497.5 shares at PPS 1.00: final Senior NAV and supply are both 997.5, preserving PPS 1.00 while the exiting holder still bears the finalized loss.

The live-pricing scenarios are reproduced in `test/PoC/Cyfrin/MTMSeniorExitRecoveryPolicy.t.sol`. These outcomes are policy acceptance, not a claim that round trips are allocation-neutral.

---

## 11. Invariants

Implementations MUST preserve the following:

- At reconciliation, the split MUST conserve strategy assets and external insurance claims:

  ```text
  jrtNavT1Real + srtNavT1 + reserveNavT1 + underwriterFeeNavT1
      = navT1 + insuranceAmountT1
  ```

  Insurance claims back Senior outside the strategy; accrued underwriter fees are a separate liability bucket. Neither may be omitted from this identity.
- Live NAV views MUST apply the configured projection rules. The reconciliation identity above MUST NOT be applied directly to projected or conservative redemption NAVs: projection can include expected fee deductions and capped allocations without booking the corresponding reserve, fee or insurance changes.
- Pure MTM updates MUST NOT advance settled NAV.
- Multiple MTM updates in one epoch MUST NOT double count Senior projection.
- Temporary MTM losses or gains MAY recover before reconciliation without changing settled NAV.
- Reconciliation MUST replace MTM projection with realized NAV allocation.
- If the final settled NAV is lower or higher than an earlier MTM quote, the earlier projected allocation MUST be unwound before realized allocation.
- `navMTMTimestamp` MUST NOT be older than `navT1Timestamp`.
- Equal snapshot timestamps MUST NOT report different NAV values.

---

## 12. Compatibility

`MTMAccounting` is intended as an accounting implementation alongside existing DYS accounting. Existing strategies that only support settled NAV MAY use the default `Strategy.totalAssetsSnapshot()` implementation.

The default snapshot reports fresh live NAV for both observations when the supplied accounting anchor is at or after the current block timestamp. This avoids conflicting equal-time observations after same-block flows, including rounding differences, and keeps accounting consistent with current token conversion rates. Same-block gains and losses reconcile immediately, including small rounding changes. Once time advances beyond the accounting anchor, the strategy's normal settled-NAV and cooldown rules apply. Strategies requiring different observation timing MUST override the default snapshot with consistent NAVs and timestamps; MTM accounting continues to reject inconsistent snapshots.

Deployments SHOULD enable `useMTMProjection` only for strategies that can provide a meaningful live MTM NAV. Deployments SHOULD enable `useConservativePrice` when deposits and redemptions must be protected from stale epoch prices during open MTM epochs.
