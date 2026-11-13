# SIP 06: Senior True-Up

## Overview

This SIP defines the mechanism for reconciling Senior (SRT) NAV at epoch boundaries in DYSAccounting. MTMAccounting extends this model with signed projection, as described in SIP-10.

During the epoch:

- Senior NAV (`srtNav`) is continuously increased using projected returns
- This increase is funded by a continuous transfer of value from Junior (JRT)

At reconciliation:

- Realized PnL from the underlying strategy replaces the projected Senior PnL

This ensures:

- Smooth NAV evolution during the epoch
- Correct economic allocation at true-up

## Terminology

- **PnL**: Absolute profit/loss over the epoch (can be negative)
- **Gain**: Deprecated, replaced by PnL
- **srtNav**: Senior NAV during the epoch. Includes projected PnL and represents effective Senior assets
- **jrtNav**: Junior real NAV after continuous transfers to Senior
- **jrtNavProjected**: Junior NAV used for projection
- **srtPnLProjected**: Accumulated projected Senior PnL during the epoch
- **srtPaidProjected**: Net projected Senior gain already paid on exits; treated as zero under conservative pricing
- **srtNavTime**: Senior asset-time excluding insurance claims backed outside the strategy, before subtracting live projection asset-time
- **srtProjectedPnLTime**: Asset-time of positive live Senior projection (`max(0, srtPnLProjected - srtPaidProjected)`)
- **navTime**: Asset-time of Senior NAV, projected Junior NAV and reserve NAV
- **navTimeNet**: Asset-time of stored strategy NAV, excluding external insurance claims and projected NAV

## Senior NAV During the Epoch

Senior NAV is continuously increased using projected returns:

```solidity
srtNav += calculatedPnL;
srtPnLProjected += calculatedPnL;
```

Important:

- `srtNav` is both:
  - projected NAV
  - effective Senior asset balance during the epoch
- this works because projected PnL is continuously transferred from Junior to Senior
- therefore, Junior NAV decreases accordingly during the epoch

## Asset-Time Tracking (DYS)

To correctly compute the true-up, the system MUST track time-weighted NAV.

### Accrual Rule

Accrue using the pre-change balances before flows and accounting changes. The following DYS pseudocode uses `srtNav` for stored `srtBaseNav` and `nav` for stored strategy NAV:

```solidity
function _accrueAssetTime() internal {
    uint256 dt = block.timestamp - lastAccrual;
    if (dt == 0) {
        return;
    }

    uint256 strategyBackedSenior = Math.saturatingSub(srtNav, insuranceAmount);
    uint256 liveProjection = Math.saturatingSub(srtPnLProjected, srtPaidProjected);
    uint256 systemAssets = srtNav + jrtNavProjected + reserveNav;

    srtNavTime += strategyBackedSenior * dt;
    srtProjectedPnLTime += liveProjection * dt;
    navTime += systemAssets * dt;
    navTimeNet += nav * dt;

    lastAccrual = block.timestamp;
}
```

Critical:

- Accrue the elapsed interval before changing the balances or claims used to weight it.
- Insurance claims do not earn a share of strategy PnL merely because they are included in Senior NAV.
- There is no separate `jrtNavTime` tracker; Junior receives the residual allocation.

In MTM, negative live projection is restored when accruing Senior asset-time:

```
strategyBackedSenior = max(0, srtNav + max(0, srtPaidProjected - srtPnLProjected) - insuranceAmount)
```

Only positive live projection contributes to `srtProjectedPnLTime`. This keeps temporary MTM losses from reducing settled Senior exposure.

## True-Up (Reconciliation)

At epoch end:

1. Accrue asset-time up to the current timestamp
2. Use realized PnL from the underlying strategy

### Senior Allocation

In DYS and MTM, the allocation risk premium uses tranche NAVs with tracked Senior projection and its Junior mirror unwound. Actual deposits, exits and other accounting changes remain in this basis; it is not a frozen epoch-start ratio. APR updates still use the current tranche ratio.

For proportional reconciliation, using fractional `RiskPremium` and the accrued trackers:

```
seniorTime = navTime > 0 ? srtNavTime : max(0, seniorNavAfterProjectionUnwind - insuranceAmount)
grossTime = navTime > 0 ? navTime : navT0
seniorTimeNet = max(0, seniorTime - srtProjectedPnLTime)
totalTimeNet = navTimeNet > 0 ? navTimeNet : navT0
srtFactor = 1 - RiskPremium

srtPnL = grossTime == 0 || totalTimeNet == 0
    ? 0
    : allocationPnL * srtFactor * seniorTimeNet / totalTimeNet
```

`allocationPnL` is strategy PnL after repayment of realized-loss insurance claims but before the new reserve performance fee. In code it is `pnl + reserveIncrease`, because `pnl` has already had that fee deducted. The proportional calculation rounds toward zero for both gains and losses.

The instantaneous NAV fallback covers reconciliation without accumulated asset-time, including same-block flows. A zero denominator produces zero Senior allocation, including an insured wipeout with no strategy asset-time.

This is the initial allocation, not final Senior PnL. Valuation scaling of positive realized gain, benchmark entitlement, paid-projection treatment, the Senior floor, underwriter fees and the loss waterfall are applied afterwards. Rate-based reconciliation uses its separate formula when a nonzero starting rate is available; otherwise it falls back to this proportional calculation.

### Senior Floor

Using fractional rates, apply the floor only when enabled and the adjusted Senior PnL is negative:

```
srtNavTarget = srtNav + realizedPnL
if (floorRate > 0 && realizedPnL < 0) {
    baseline = max(0, windowStartSrtNav + windowNetFlows)
    effectiveRate = floorRate * (24 hours + max(0, timestamp - windowEnd)) / 24 hours
    srtNavFloor = baseline * max(0, 1 - effectiveRate)
    srtNavTarget = max(srtNavTarget, srtNavFloor)
}
```

Here `srtNav` is the Senior NAV after unwinding projection, and `realizedPnL` is Senior's adjusted PnL at the floor step. A zero `floorRate` disables the daily floor calculation. Separately, when `useBenchmarkProjection` is false and `floorRate` is zero, DYS/MTM replace the initial negative Senior PnL allocation with zero. Senior can still lose assets later through the loss waterfall; this is not unlimited loss protection. See [Daily Loss Floor](#daily-loss-floor-senior-tranche) below for flow adjustments and window rollover.

### Junior Allocation

```
jrtPnL = PnL - srtPnL
```

## True-Up Based on Exchange Rates

The contract may track the underlying exchange rate at the projection start (`rateT0`) and at the reconciliation (`rateT1`) to calculate the expected realized PnL for Seniors.
This allows tracking specific sub-strategy performance in multi-strategy setups.

### NAV Updates

The following DYS pseudocode shows projection unwind and realized allocation. Fee, insurance and loss-waterfall adjustments are handled separately by the full reconciliation.

```text
// Return the projection previously funded by Junior.
projUndo = min(srtPnLProjected, srtNav);
srtNav = srtNav - projUndo;
jrtNav = jrtNav + projUndo;

// Apply each tranche's realized PnL.
srtNav = srtNav + srtPnL;
jrtNav = jrtNav + jrtPnL;
jrtNavProjected = jrtNav;
srtPnLProjected = 0;
```

Explanation:

- during the epoch, Senior projection increases `srtNav` and reduces Junior real NAV
- at true-up:
  - remove the unwindable projection from Senior and reimburse Junior by the same amount
  - apply each tranche's realized PnL
- the unwind is capped by available Senior NAV, matching the implementation after large Senior exits
- unwinding projection conserves combined tranche NAV; Junior then receives its residual realized PnL

### Reset After True-Up

```solidity
srtNavTime = 0;
srtProjectedPnLTime = 0;
navTime = 0;
navTimeNet = 0;
srtPnLProjected = 0;

lastAccrual = block.timestamp;
```

### Summary

The initial proportional Senior allocation is:

```
srtPnL = allocationPnL * (1 - RiskPremium) * seniorTimeNet / totalTimeNet
```

Subject to the zero-denominator guard and fallback described above, this formulation:

- avoids explicit APR conversion
- is consistent with DYS-based accounting
- weights strategy-backed, unprojected Senior exposure

# Daily Loss Floor (Senior Tranche)

The Accounting contract enforces a configurable **daily loss floor** for the Senior tranche (e.g. `-0.1%` per day). A zero `floorRate` disables the floor.

DYS and MTM automatically disable the floor on Junior depletion or when insurance coverage is allocated. A depeg alone suspends performance fees and reserve accrual from tranche fees but preserves the floor while Junior can cover the shortfall. Recovery does not restore these settings automatically; see [SIP-07, Section 8.4](SIP-07-nav-loss.md#84-automatic-fee-and-floor-suspension).

The floor uses a **rolling 24h window with a fixed starting NAV and a flow-adjusted baseline**. The loss allowance scales with that baseline rather than remaining a fixed amount throughout the window.

### Definitions

- `windowStartSrtNav` - Senior NAV at window start (anchor)
- `windowNetFlows` - cumulative net Senior flows and adjustments to the protected position during the window
- `windowEnd` - end timestamp of the current window

### Core formulas

For an enabled floor, using fractional rates (`floorRate = 0.001` for a 0.1% allowance):

```
baseline = max(0, windowStartSrtNav + windowNetFlows)
allowedLoss = baseline * min(1, floorRate)
srtNavFloor = baseline * max(0, 1 - floorRate)
```

Ordinary deposits and withdrawals update net flows as:

```
windowNetFlows = windowNetFlows + srtAssetsIn - srtAssetsOut
```

Deposits increase the absolute loss allowance; withdrawals reduce it. Neither is treated as PnL, and neither unconditionally restarts the window.

Valuation insurance credit is part of the protected Senior position. Credit additions increase `windowNetFlows`, and credit unwinds decrease it. Senior fees transferred to the reserve and explicitly accepted insurance claim write-downs also reduce the baseline.

For a window-start NAV of 1,000 and a 1% allowance:

| Net Senior flows | Baseline | Allowed loss | Senior floor |
| --- | ---: | ---: | ---: |
| 0 | 1,000 | 10 | 990 |
| +500 | 1,500 | 15 | 1,485 |
| -900 | 100 | 1 | 99 |

### Accounting during the window

The floor can raise the Senior target before the loss waterfall only when `floorRate > 0` and Senior's adjusted `realizedPnL < 0`:

```
srtNavRealized = srtNav + realizedPnL
srtNavTarget = srtNavRealized
if (floorRate > 0 && realizedPnL < 0) {
    srtNavTarget = max(srtNavRealized, srtNavFloor)
}
```

Actual protection remains subject to the available backing and the accounting contract's loss waterfall.

Properties:

- The starting NAV stays fixed within the window, but the baseline and absolute loss allowance change with net flows.
- Withdrawals do not leave the remaining Senior capital with the original, larger absolute loss allowance.
- Deposits increase the absolute loss allowance in proportion to the added capital.
- Gains are unrestricted by the floor.

### Window rollover

At reconciliation, when its accounting timestamp reaches or exceeds `windowEnd`, apply the existing window's floor before starting a new window. DYS uses `block.timestamp`; MTM uses the timestamp of the accounting checkpoint.

#### Step 1 - extend the rate for inactivity

If the accounting timestamp is later than `windowEnd`, extend the rate proportionally:

```
dT = timestamp - windowEnd
extendedRate = floorRate * (24 hours + dT) / 24 hours
```

The extended allowance uses the **flow-adjusted baseline**, not the window-start NAV alone:

```
allowedLoss = baseline * min(1, extendedRate)
srtNavFloor = baseline * max(0, 1 - extendedRate)
```

The floor is bounded at zero once the extended rate reaches 100%.

#### Step 2 - apply accounting using the extended floor

Apply the Senior target and loss waterfall using `srtNavFloor`.

#### Step 3 - start a new window

After reconciliation:

```
windowStartSrtNav = srtNav
windowNetFlows = 0
windowEnd = timestamp + 24 hours
```

Changing the configured floor rate explicitly resets the window as well.

#### Key properties

- The floor is relative to a fixed starting NAV adjusted for net flows.
- The loss allowance scales with the protected position and extends proportionally during inactivity.
- Ordinary flows do not unconditionally reset the window.
- There is no dependency on calendar timestamps such as midnight.
