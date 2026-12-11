# Known trade-offs

This register records accepted limitations, policy decisions, and open issues so they can be reviewed later. Each entry's status states whether it is accepted. Acceptance does not mean an issue is fixed or that its impact is negligible.

## Maintenance

- Give each entry a stable ID, status, source reference, affected behavior, acceptance rationale, impact, mitigation, and reconsideration criteria.
- Revisit affected entries when accounting, fees, limits, or integrations change. Record any new evidence or changed assumptions.
- For a fix, preserve the entry, mark it **Resolved**, and add the commit and regression-test references.
- Do not treat transaction simulation as a guarantee: state can change between simulation and execution.

## KT-001: Junior withdrawal maximum can omit the effect of fee booking

**Status:** Accepted implementation limitation
**Reference:** Cyfrin f-76, "Exit fees on Junior withdrawals"

### Behavior and conditions

When the Junior coverage limit binds and part of the exit fee goes to the reserve, `Tranche.maxWithdraw` can exceed the amount execution permits. The quote caps the net payout using the current accounting limit. Execution books the fee first, reducing Junior NAV, then checks the withdrawal against the reduced limit.

Example, in base-asset units:

1. Junior NAV is 100, Senior NAV is 900, and the minimum Junior/Senior ratio is 5%. The accounting withdrawal cap is 55.
2. The Junior exit fee is 0.1%, with 50% retained by Junior. The maximum view reports 55.
3. Withdrawing 55 net requires approximately 0.055055 in fees, of which 0.027527 goes to the reserve.
4. Junior NAV becomes approximately 99.972472 before the withdrawal check. The remaining cap is approximately 54.972472, so withdrawing 55 reverts with `WithdrawalCapReached`.

These figures illustrate the calculation; integer rounding applies in execution. The issue affects both base-asset and token-specific withdrawal maxima when this accounting cap binds.

### Acceptance rationale

Retain the simpler balance-based fee quote rather than derive an exact fee-adjusted accounting cap. Public Tranche maxima now include the separate Junior share-lock admission limit, while transaction paths retain the original internal balance/accounting checks to avoid duplicating coverage calculations.

A conservative fix was evaluated and reverted: cap gross shares before deducting the exit fee. In the example it reports 54.945, treating the entire fee as consuming headroom even when Junior retains part of it.

### Impact and mitigation

A user or integration submitting the advertised maximum can encounter a revert and pay transaction gas. The transaction rolls back; the existing execution limit remains enforced. This is an optimistic maximum, not merely a conservative underestimate.

### Reconsider when

- Integrations require the reported maximum to execute reliably.
- Failed maximum withdrawals become frequent or fee settings make the gap material.
- A shared fee calculation can make the quote accurate at acceptable cost.

### Possible fix and validation

Cap gross shares before computing the net quote, or derive a tighter maximum that accounts for the reserve portion of the fee and rounding. Preserve the execution guards.

Replace `balanceOf(owner)` with a fee-aware `maxRedeem(owner)` calculation.

## KT-002: Senior deposit maximum can overstate capacity before an MTM update

**Status:** Accepted implementation limitation
**Reference:** Cyfrin f-76, "Open market-value gains (MTM markets)"

### Behavior and conditions

`MTMAccounting.maxDeposit` uses the stored Junior/Senior split. A deposit first refreshes accounting. With live MTM projection, an open gain can move value from Junior to Senior and reduce the room for new Senior deposits. The pre-update maximum can therefore exceed the limit checked during execution, even without a market change between the quote and transaction.

In the auditor's scenario, stored Junior NAV is 100 and Senior NAV is 500. With a 6% deposit coverage buffer, the view reports approximately 1,166.67. After a pending MTM gain of 100 is applied under that scenario's risk settings, the deposit capacity falls to approximately 430.56. Depositing the earlier maximum reverts with `DepositCapReached`.

### Acceptance rationale

Avoid reproducing the prospective accounting split in maximum views solely to match the state that execution will establish. Doing so adds calculation and maintenance complexity.

### Impact and mitigation

A deposit at the advertised maximum can revert. Execution still enforces the refreshed accounting limit and rolls back the failed transaction.

Simulate the exact deposit, including its accounting update, and adjust the amount if needed. Where supported, refreshing accounting before obtaining a new quote reduces this discrepancy, but does not guarantee unchanged state until execution. A small fixed margin is insufficient for potentially large MTM adjustments.


### Possible fix and validation

Derive the maximum from the same prospective Junior/Senior state that execution would establish, without mutating storage. Keep its fee, projection, valuation, and insurance treatment consistent with execution.

## KT-003: Projected reserve fees use an approximate cumulative gain

**Status:** Accepted approximation after mitigation
**Reference:** Cyfrin f-115, projected reserve fees below the high-water mark

### Behavior and conditions

DiscreteAccounting and the APR-projection paths in DYSAccounting and MTMAccounting estimate prior projected gain as `max(0, jrtNavProjected - jrtBaseNav)`. Adding this to settled NAV lets the projected reserve-fee calculation recognize progress toward the high-water mark across accounting updates, without a new storage tracker.

This is not cumulative gross strategy gain: previously projected reserve fees, expected underwriter fees, and projection forfeitures can reduce the estimate. Residual fee underestimation and update-frequency differences remain possible. Reconciliation continues to calculate the actual fee from realized NAV.

### Impact and mitigation

Projected Junior NAV can still be overstated relative to the eventual fee. Depositors may overpay and live-priced exits may benefit at remaining holders' expense. Conservative redemption pricing limits the exit exposure but does not correct deposit pricing. Reconciliation corrects remaining NAV, not completed flows.

In the tested 10-million-unit market, the original approximately 915.89-unit fee-related cadence gap becomes negligible without flows or underwriter fees. Flow cases and expected underwriter fees retain smaller discrepancies; these scenario results are not universal bounds.

### Possible fix and validation

Track cumulative gross projected gain with consistent treatment of flows, fees, forfeitures, and reconciliation resets. The current policy regressions are in `test/PoC/Cyfrin/ProjectedReserveFeeCadence.t.sol`, covering the auditor scenario, deposits, exits, underwriter fees, and conservative DYS/MTM exits. Their cadence tolerances apply only to those fixtures and do not guarantee exact fee amounts.

## KT-004: Temporary Junior capital can expand Senior admission capacity

**Status:** Accepted policy
**Reference:** [SIP-01, redemption amount used for band selection](SIPs/SIP-01-share-lockup-redemption.md#611-redemption-amount-used-for-band-selection)

### Behavior and conditions

The accounting ratios are checks at the time of each action, not commitments by individual Junior holders. With a 6% Senior admission buffer and a 5% ordinary Junior withdrawal limit, Junior 300 and Senior 5,000 can become Junior 360 and Senior 6,000 through deposits. Where exit rules permit, withdrawing the added 60 Junior leaves the market at 5% and consumes ordinary Junior withdrawal headroom. This example ignores fees and NAV changes.

### Acceptance rationale

The buffer limits new Senior admission but does not bind the Junior capital that enabled it. Junior holders retain the right to exit under the configured exit rules. Enforcing a holding period or capital commitments would change that policy and require additional tracking, including treatment of share transfers.

### Impact and mitigation

Exit-band selection now includes the requested redemption amount. In the example above, a request to withdraw 60 Junior selects its band using approximately 5% coverage, rather than the current 6%. If that band requires a lock, the request enters the cooldown even if the current band allows an immediate exit. This strengthens the cooldown mitigation without committing the deposited capital permanently.

Other Junior holders can lose ordinary withdrawal capacity. Low-coverage cooldowns delay ordinary finalization and keep shares exposed to losses; permitted early exits retain their fee and ratio checks. Without a lock in the applicable band, the immediate round trip is allowed. Operators should configure exit bands according to the intended exposure period; no particular deployed lock duration is assumed here.

Matured cooldown withdrawals bypass the accounting ratio restriction, subject to pauses and other execution checks. Consequently, the minimum ratio is not an unconditional post-redemption floor. A larger admission buffer does not permanently commit Junior capital.

## KT-005: Standard withdrawal maxima exclude strategy route limits

**Status:** Accepted integration limitation
**Reference:** Cyfrin f-76, strategy withdrawal route limits

### Behavior and conditions

`Tranche.maxWithdraw(owner)` and `Tranche.maxRedeem(owner)` report token-independent protocol maxima, denominated in base assets and shares respectively. They include protocol restrictions but do not include strategy route limits. A standard maximum can therefore remain positive while the `asset()` withdrawal route is paused or has a lower strategy capacity.

This intentionally differs from standard ERC-4626 expectations, where these maxima describe withdrawals through the vault's `asset()` route.

### Acceptance rationale

The same maxima are used internally by withdrawals and redemptions in other supported tokens. Keeping them token-independent avoids applying the base-token route's pause or capacity to an otherwise enabled route.

### Impact and mitigation

Generic ERC-4626 integrations can submit a withdrawal within the advertised standard maximum and encounter a revert. Execution still enforces the selected route's strategy limits and rolls back the failed transaction.

Integrations should query `maxWithdraw(token, owner)` for the selected withdrawal route. Its result is denominated in that token's units, not shares or necessarily base assets. Saturn's strategy hook returns zero for unsupported or paused withdrawal routes. Token-aware queries do not remove the other accepted maximum-view limitations in this register, and state can change before execution.

### Reconsider when

- Generic ERC-4626 integrations require the standard maxima to reflect the base-token route.
- Route-independent internal checks can be separated from public maxima without blocking enabled alternate routes, share-lock requests, or fee burns.

### Possible fix and validation

Apply the `asset()` route's strategy limit to public standard maxima while retaining separate token-independent execution checks where required. The current policy and Saturn route behavior are covered by `test/PoC/Cyfrin/TrancheMaxViewsSaturnRoutePauses.t.sol`, including independent tranche/token pauses, reopening, and an enabled sUSDat exit while USDat is paused.

## KT-006: Senior exits can bear live depeg losses before insurance reconciliation

### Behavior and conditions

With MTM projection enabled during a valuation loss, live strategy losses can consume Junior backing already pledged to Senior. Additional insurance protection for that shortfall may not be recognized until reconciliation, despite available capacity. Junior need not be depleted in stored NAV, and an existing insurance claim is not required. Conservative pricing still uses the lower live NAV.

### Acceptance rationale

Redemptions reflect live losses immediately. The protocol accepts the timing difference rather than adding coverage allocation and unwind handling for this projected-loss case. Earlier exiters receive no retrospective compensation; remaining holders can benefit from coverage recognized at reconciliation.

### Impact and mitigation

In the auditor's example, Senior effective NAV falls from 2,500 to 2,400 base assets. A 10% holder exits for 240 instead of 250; sufficient insurance at reconciliation restores the remaining holders to 2,250. An epoch duration limits the time window, not the possible percentage shortfall.

After a valuation loss, the operator assesses market conditions and may set the strategy epoch duration to zero. This requires the strategy to return fresh settled and live NAV together, with consistent timestamps, so new NAV changes reconcile on the next accounting update. It must not hide losses by returning stale settled NAV. Checkpoint and fund new coverage before reopening redemptions. With a nonzero epoch and redemptions enabled, the timing risk remains accepted.


### Possible fix and validation

Align projected valuation-loss coverage with available live Junior backing, including repeated updates, recovery, reconciliation and actual insurance payouts. The accounting-level scenarios in `test/PoC/Cyfrin/LiveMtmLossDuringDepegUncovered.t.sol` reproduce the accepted behavior; they do not execute a full Tranche/CDO withdrawal or vault payout. See [SIP-10, Section 10.1](SIPs/SIP-10-mtm-projection.md#101-live-losses-during-a-valuation-loss).

## KT-007: Dynamic risk premium can change a deposit quote at checkpoint

**Status:** Resolved; regression-tested
**Reference:** FLOW-03, `test/regression/FullStackSettlement.t.sol`

### Behavior and impact

Previously, the checkpoint before a deposit changed the stored tranche ratio, so pricing recalculated the same MTM gain with a different premium. Execution could mint fewer shares than previewed.

MTM allocation now calculates the premium from the NAVs reconstructed after unwinding projection. The projection no longer changes its own allocation premium. Regression tests cover deposit quotes, repeated checkpoints, gain/loss recovery, depeg, user flows, and two-pass reconciliation. APR updates continue to use the current tranche ratio.

## KT-008: Exit-band selection uses an approximate reduction in unlocked NAV

**Status:** Accepted approximation
**Reference:** [SIP-01, redemption amount used for band selection](SIPs/SIP-01-share-lockup-redemption.md#611-redemption-amount-used-for-band-selection)

### Behavior and conditions

Exit-band selection subtracts the requested base-asset amount from the relevant tranche's unlocked NAV before calculating coverage. `withdraw` supplies the net requested amount converted to base assets; `redeem` supplies the gross value of the shares before exit fees.

This amount does not necessarily equal the actual reduction in unlocked NAV. Fees, fee retention, rounding, and differences between redemption pricing and the stored-NAV value of locked shares can affect the result. Near a boundary, equivalent withdrawal and redemption requests may select different bands.

The admission floor for new Junior share locks reuses this estimate. Coverage rounds down to ppm before comparison with Accounting's 18-decimal minimum ratio, so a floor with sub-ppm precision can conservatively reject an exact-floor request. This check is not an exact post-lock NAV guarantee. It runs only for nonzero Junior requests entering a lock; configuration must keep the lowest Junior band locked and its threshold above the minimum ratio. These configuration relationships are not enforced on-chain, and off-chain validation is deferred. See [SIP-01, Section 6.1.4](SIPs/SIP-01-share-lockup-redemption.md#614-minimum-coverage-for-new-junior-locks).

### Acceptance rationale

The estimate captures the effect of a large exit on coverage without solving iteratively for a fee that itself depends on the selected band. Small coverage differences from fees and rounding are accepted.

This acceptance also applies to the unlocked-coverage admission floor: it is a soft boundary, and fees or share-conversion rounding may leave coverage slightly below the minimum after a request. No additional gross-amount coverage check is performed for `withdraw`, and no fixed error bound is enforced. Further nonzero Junior requests entering a lock are blocked while measured coverage remains below the minimum; existing requests retain their finalization bypass. This does not relax Accounting's separate total-NAV checks. See the [15 bps fee example in SIP-01](SIPs/SIP-01-share-lockup-redemption.md#614-minimum-coverage-for-new-junior-locks).

### Impact and mitigation

A small coverage difference near a boundary can select a different lock period or fee; the difference in exit terms need not be small. The selected band does not replace the existing balance, pause, or accounting-limit checks. Operators should consider this approximation when configuring adjacent bands.

### Reconsider when

- Boundary differences materially affect users or integrations.
- Fee or pricing changes make the requested amount a poor estimate of the reduction in unlocked NAV.
- A consistent calculation becomes practical without iterative band and fee selection.

### Validation

[RedemptionAmountCoverage.t.sol](../test/regression/RedemptionAmountCoverage.t.sol) and [Exit.spec.ts](../test/tranches/cooldowns/Exit.spec.ts) cover amount-dependent band selection for withdrawals and redemptions, including boundary cases. These tests do not establish an error bound between estimated and actual post-execution coverage.

## KT-009: Exit previews and maxima can use a different band from execution

**Status:** Accepted quoting limitation
**Reference:** [SIP-01, quotes and compatibility](SIPs/SIP-01-share-lockup-redemption.md#613-quotes-and-compatibility)

### Behavior and conditions

Withdrawal and redemption execution select the exit band using coverage adjusted for the requested amount. Existing `preview*` calculations and the fee quotes used by withdrawal maxima retain their current-coverage behavior. The two-argument `calculateExitMode(tranche, owner)` also retains that behavior.

A request that crosses a coverage boundary can therefore select a different lock period or fee during execution, even without an intervening state change. An advertised maximum may fail execution checks. This is separate from the fee-booking limitation in KT-001.

Previously, maximum views also omitted the unlocked-coverage admission floor for new Junior locks. This part is now mitigated: public `maxRedeem` and both `maxWithdraw` overloads use `CDO.maxWithdrawUnlocked`, which reads `Accounting.totalAssetsLiveAndSettled()`, takes the minimum Junior NAV and maximum Senior NAV, and values pending Junior locks against that Junior NAV. It calculates the remaining headroom using the Accounting ratio, rounding required backing up. The existing Accounting limit still caps this quote and may retain stored-NAV restrictions, depending on the Accounting implementation. Without a configured Silo, the existing Accounting limit is returned. Configured ratios must have at most three decimal places to match the admission guard's ppm precision without an intermediate conversion. This quote applies the unlocked floor independently of the selected exit band and includes all outstanding Senior claims, including locked shares. Transaction paths and `CDO.maxWithdraw` retain their existing accounting limits; the actual request is checked separately. Regression tests in `test/regression/RedemptionAmountCoverage.t.sol` cover pending locks, executable fee-free maxima, sub-ppm floors, bypasses, and token-route limits. The Junior quote takes the minimum of headroom on these conservative NAVs and the existing Accounting limit, preserving its prospective-NAV restrictions; accounting updates can still change the executable limit. This does not resolve fee-band mismatches or the other maximum-view limitations.

### Acceptance rationale

Keep the existing fee quote calculations while adding the share-lock admission cap to public maxima. Internal transaction checks avoid repeating the public coverage calculation. Differences caused by fee-band changes remain accepted.

### Impact and mitigation

Integrations must not treat a preview or maximum as a guarantee of the executed fee, immediate payout, or successful withdrawal. A locked request pays no assets immediately; its eventual payout depends on the share price at finalization. Direct exits can also differ from their previews when the selected fee changes.

Use the amount-aware `calculateExitMode(tranche, owner, baseAssetsOut)` to inspect the expected band, with the amount convention described in SIP-01. Simulate the exact transaction and use available fee and lock-period guards. The mode query alone does not reproduce every execution check, and state can change after a query or simulation.

### Reconsider when

- Integrations require previews and maxima to match amount-aware execution.
- Boundary-related quote differences or failed withdrawals become frequent.
- Shared quote and execution logic can provide consistent results at acceptable cost.

### Possible fix and validation

Make exit previews amount-aware and derive maxima under the same band and fee rules as execution. Validate direct-exit quotes, lock transitions, fee changes, and executable maxima at each boundary. The amount-aware execution tests referenced in KT-008 do not establish preview or maximum consistency.
