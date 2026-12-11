---
SIP: 01
Title: Share Lock-Up Redemption Mechanism for Tranche Vaults
Author: Strata Protocol Contributors
Status: Final
Type: Protocol
Created: 2025-12-15
---

# Tranche Vault — Share Lock-Up Redemption Specification

## 1. Overview

This specification defines a **share lock-up redemption mechanism** for Tranche Vaults (Junior and Senior tranches) that introduces a cooldown period on shares rather than on assets.

Under this mechanism:

* Users initiate a redemption request by transferring shares into a Silo Contract.
* Shares remain locked for a predefined lock-up period.
* After the lock-up period elapses, the user may finalize the redemption.
* The final exchange rate is determined at the time of finalization.
* Asset transfer occurs directly from the Tranche Vault at finalization.

This design preserves ERC-4626 compatibility while enabling delayed liquidity and controlled redemption flows.

---

## 2. Actors

* **User**: An externally owned account (EOA) or contract initiating a redemption.
* **Receiver**: An account that receives the assets upon redemption. Per the ERC-4626 specification, the receiver MAY be different from the User.
* **Tranche Vault**: An ERC-4626-compatible vault managing Junior or Senior tranche shares.
* **Silo Contract**: - A contract responsible for holding locked shares and executing final redemption on behalf of users.
* **Strategy**: The underlying asset manager (may require unstaking prior to asset withdrawal, e.g., USDe).

---

## 3. Current Redemption Flow (Reference)

The current (non lock-up) redemption flow is as follows:

1. User calls `redeem` or `withdraw`
2. Vault calculates redeemable assets (excluding fees)
3. Vault burns the corresponding shares
4. Vault transfers assets:

   * Directly to the receiver, or
   * To an unstaking / cooldown contract used by the Strategy

---

## 4. Lock-Up Redemption Flow (When Enabled)

### 4.1 Redemption Request Phase

1. User initiates a redemption request via `redeem` or `withdraw`
2. Instead of burning shares:

   * The Tranche Vault transfers the specified shares to the Silo Contract

3. The Silo Contract records:

   * User address
   * Receiver address
   * Share amount
   * Lock-up end timestamp

At this stage:

* No assets are transferred
* Only fee shares are burned to accrue fees in accounting
* The user may finalize the redemption before the lock-up period expires only if an ExitFee is specified for the Vault by the Protocol
* The user may cancel the lock-up; in this case, the request is dismissed and the shares are transferred back to the user.

---

### 4.2 Finalization Phase

After the lock-up period has elapsed:

1. The user triggers finalization via the Silo Contract
2. The Silo Contract calls `redeem` on the Tranche Vault **on behalf of the user**
3. The Tranche Vault:

   * Detects that the shares owner is the Silo Contract
   * Skips any lock-up or cooldown logic
   * Skips fee accrual (if fees are active at the time of finalization)
   * Processes the redemption as a direct ERC4626 redemption request
4. The Tranche Vault:

   * Burns the locked shares
   * Calculates the redeemable assets using the **current exchange rate**
5. Asset handling:

   * If the asset is directly withdrawable, assets are transferred to the user
   * If unstaking is required (e.g. USDe), the unstaking process is executed before transfer
6. During finalization, the user MAY specify the desired output asset (e.g. USDe or sUSDe)

---

## 5. Exchange Rate Determination

* The exchange rate used for redemption is determined **at the time of finalization**
* No price or asset amount is snapshotted at request time
* Users remain fully exposed to vault performance (positive or negative) during the lock-up period

---

## 6. Lock-Up Duration and Fees

The protocol MAY apply a **coverage-dependent lock-up period** and associated fees to share redemptions when the Share Lock-Up mechanism is enabled.

All parameters described in this section are **evaluated at redemption request time** and remain immutable for the lifetime of the corresponding lock-up entry.

### 6.1 Lock-Up Duration

The protocol MAY define up to **two coverage thresholds** (`C₀`, `C₁`) that partition the coverage space into **three mutually exclusive ranges**, each associated with a predefined lock-up duration.

Let `Coverage` be the estimated unlocked coverage **after including the requested redemption amount**, as defined below. The same calculation applies to `withdraw` and `redeem`, including requests that move the vault from a no-lock band into a locked band.

| Coverage Range       | Applicable Lock-Up Duration |
| -------------------- | --------------------------- |
| `Coverage ≤ C₀`      | `lockupSeconds[0]`          |
| `C₀ < Coverage ≤ C₁` | `lockupSeconds[1]`          |
| `Coverage > C₁`      | `lockupSeconds[2]`          |

Properties:

* Coverage thresholds MUST be strictly increasing (`C₀ < C₁`) or equal (`C₀ == C₁`) - this effectively disables the `C₁` range
* Each range maps to exactly one lock-up duration
* A lock-up duration of `0` seconds represents **immediate finalization eligibility**
* The selected lock-up duration is recorded in the Silo Contract at request time and MUST NOT change afterwards

---

### 6.1.1 Redemption Amount Used for Band Selection

The Vault first updates accounting, then determines the request amount `A` in base-asset units:

| Entry point | Amount `A` |
| --- | --- |
| `withdraw(token, tokenAmount, ...)` | The requested net output converted to base assets by the Strategy, rounding down. No exit fee is added to this coverage input. |
| `redeem(shares, ...)` | The gross redeemable value of the shares before exit fees, using `quoteRedeem(shares, 0)` and the applicable redemption price. |

Let `J` and `S` be the current unlocked Junior NAV and total Senior NAV from Section 8. `StrataCDO` adjusts only the tranche being redeemed:

```text
Junior request: J_after = max(J - A, 0); S_after = S
Senior request: J_after = J;            S_after = max(S - A, 0)

CoveragePpm = floor(J_after * 1_000_000 / S_after)
```

If `S_after` is zero, coverage is `uint32.max`. Otherwise, the result is capped at `uint32.max`. The zero check MUST run after applying the request amount. `SharesCooldown` uses this adjusted coverage to select the band; it does not calculate the NAV adjustment itself.

This is an intentional approximation for selecting a band, not an exact forecast of post-execution NAV. It does not solve for the selected fee, fee retention, or the stored-NAV value of the shares that will be locked. In particular, `withdraw` uses a net amount and `redeem` uses a gross amount, so near a boundary their selections may differ. Small differences from fees and rounding are accepted; the aim is to account for the size of the exit without an iterative fee calculation.

The adjustment selects both the lock duration and the band's fee. It does not reserve assets or fix the eventual payout. Existing balance, accounting, pause, and strategy checks still apply. During Silo finalization, the shares owner is the Silo itself: the CDO bypasses band selection, avoiding a second deduction for shares already excluded from unlocked NAV.

### 6.1.2 Examples

Assume unlocked Junior NAV of 250 and Senior NAV of 1,000, zero fees, and these configured bands:

| Coverage | Lock duration |
| --- | --- |
| `Coverage <= 5%` | 7 days |
| `5% < Coverage <= 20%` | 14 days |
| `Coverage > 20%` | No share lock |

Each example starts independently at 25% coverage:

| Junior request in base assets | Adjusted coverage | Selected lock |
| --- | --- | --- |
| 10 | 24% | None |
| 50 | 20% | 14 days |
| 150 | 10% | 14 days |
| 200 | 5% | 7 days |

The inclusive upper bounds are significant: exactly 20% selects the middle band and exactly 5% selects the lower band. Lock durations need not increase as coverage falls; they follow the owner's configuration.

Senior exits move coverage in the opposite direction. With unlocked Junior NAV of 100 and Senior NAV of 1,000, a Senior request of 100 leaves about 11.11% coverage and selects 14 days. A request of 600 leaves 25% and selects no share lock.

### 6.1.3 Quotes and Compatibility

`coverage()` continues to report current unlocked coverage without a hypothetical request. The two-argument `calculateExitMode(tranche, owner)` also retains that behavior. The new overload `calculateExitMode(tranche, owner, baseAssetsOut)` includes the supplied request amount.

The existing `preview*` calculations remain unchanged. Public `maxRedeem` and both `maxWithdraw` overloads additionally account for the Junior share-lock admission floor described below. Fee quotes still use the existing current-coverage logic, so a preview can use a different fee band from execution and an advertised maximum may fail other execution checks. For a locked request, no assets are paid immediately and the final payout uses the finalization price. These are explicit quoting limitations, not a guarantee that a preview matches execution.

Integrations estimating an exit should use the amount-aware overload with the input defined in Section 6.1.1 and apply the available exit-mode, fee, and cooldown guards. Simulation can check the complete flow against current state; neither a quote nor a simulation fixes future state.

This amendment covers redemption amounts only. It does not introduce deposit-amount-aware admission or exit-band checks.

### 6.1.4 Minimum Coverage for New Junior Locks

For a nonzero Junior request whose selected band has a share lock, the CDO compares `CoveragePpm * 1e12` with Accounting's current `minimumJrtSrtRatio`. If coverage is below that floor, it returns `CoverageBlocked`. Both `withdraw` and `redeem` then revert with `UnlockedCoverageLimitExceeded()` before creating a request. Pending Silo shares are already excluded from the coverage input, so they cannot provide headroom for another Junior lock.

The check reuses the approximate request-adjusted coverage from Section 6.1.1. Coverage rounds down to whole ppm; a floor with finer precision can therefore reject an otherwise exact-floor request. Equality after scaling is permitted. This is an admission check, not a guarantee of the eventual post-finalization ratio.

For unlocked-coverage admission, the minimum is a **soft boundary**, not a guaranteed post-request floor. In particular, `withdraw` checks the net requested amount before fee shares are added. Fees and share-conversion rounding can leave actual unlocked coverage slightly below the configured minimum after the request enters the Silo. Small deviations are accepted to avoid an additional coverage calculation; the implementation does not enforce a fixed maximum deviation. This qualification applies to unlocked-coverage admission, not to the separate total-NAV checks in Accounting.

For example, assume Senior NAV of $100,000, Junior NAV of $25,000, and a Junior share price of $1, with $19,000 of Junior NAV already locked. The 5% minimum requires $5,000 of unlocked Junior backing. A $1,000 net withdrawal request uses the remaining headroom from $6,000 to $5,000. With a 15 bps fee and 50% fee retention, burning the fee shares and locking the remaining shares leaves approximately **$4,998.65 unlocked**, or **4.99865% coverage**: about **$1.35 below the target**. This assumes no other NAV or price changes and a shares-lock band charging that fee.

While measured unlocked coverage remains below the minimum, further nonzero Junior requests entering shares cooldown are blocked, including small requests. Existing requests may still finalize after their waiting period, subject to the other execution checks. Operators should keep fees small enough for this approximation to remain acceptable; larger fees or different NAV and lock balances can produce larger deviations.

Senior requests, zero-amount mode queries, and requests whose selected band has no lock skip this additional check. Silo-owned finalizations retain their bypass; matured requests remain redeemable subject to pauses and other execution checks.

Public `maxRedeem` and both `maxWithdraw` overloads use `CDO.maxWithdrawUnlocked` directly. For ordinary Junior owners, the CDO reads `Accounting.totalAssetsLiveAndSettled()` and takes the minimum of live and settled Junior NAV and the maximum of live and settled Senior NAV. It values pending Junior locks against that conservative Junior NAV and subtracts the required Senior backing from the remaining unlocked NAV. If no Silo is configured, the CDO returns the existing Accounting limit. It reads the 18-decimal ratio directly from Accounting and rounds the required backing up to base-asset units. Configuration must restrict the ratio to three decimal places (percentage values with at most one decimal place), so it is exactly representable in ppm; no intermediate ratio conversion is needed. Enforcement of this precision restriction is left to the deferred off-chain configuration validation. This quote applies the unlocked floor even when the configured band has no share lock. It preserves withdrawal pauses and valuation-loss grace periods. Senior quotes and Silo-owned finalizations retain the existing accounting-limit path. Locked Senior shares remain included in the Senior NAV because they are outstanding claims. `maxRedeem` converts the gross asset limit to shares; token-specific `maxWithdraw` retains the route limit and converts the capped amount to output-token units.

Transaction execution uses the original internal balance/accounting limit and checks the actual request through `calculateExitMode`, avoiding the extra public maximum calculation. Fee-share burns also retain the original limit. `CDO.maxWithdraw` remains unchanged, including its use by early finalization. The public quote takes the smaller of the existing Accounting limit and the unlocked headroom calculated on these conservative NAVs. The transaction admission check continues to use stored coverage NAVs after its accounting checkpoint. It therefore preserves Accounting's prospective-NAV restrictions as well. Public maxima can still differ from execution because of fees, accounting updates, or route restrictions; the new cap addresses unlocked coverage rather than guaranteeing an executable maximum.

Configuration must keep the lowest Junior band locked and its threshold above `minimumJrtSrtRatio`, comparing the values in matching units. These relationships are not enforced on-chain; off-chain configuration validation is deferred. Without them, a no-lock exit can pass the total-NAV accounting floor while falling below the unlocked floor.

---

### 6.2 Redemption Fee (Request-Time Fee)

The protocol MAY apply a **redemption fee at request time**, expressed as a percentage of shares being redeemed.

Characteristics:

* The applicable fee tier is determined using the **same coverage range selection** as defined in Section 6.1
* The fee is accrued **immediately at redemption request**
* Fee collection is implemented via burning and assets distribution according to the accounting rules
* The fee is independent of whether the redemption is later finalized, cancelled, or early-exited

---

### 6.3 Early-Exit Fee

If enabled by the protocol, a user MAY finalize a redemption **before the lock-up period has elapsed** by paying an **early-exit fee**.

Early-exit fee rules:

* The fee is calculated based on the **remaining lock-up time** at the moment of finalization
* The fee rate is defined as a **per-day penalty**
* Early-exit fees are applied **in addition to** any redemption fee already accrued at request time

If early-exit is disabled:

* Finalization attempts prior to lock-up expiry MUST revert

---

## 7. Redemption Pause Handling (`PAUSER_ROLE`)

* If redemptions are fully paused at the Tranche Vault:

   * Finalization requests from the Silo Contract MUST revert.
      - Locked shares remain held in the Silo Contract until redemptions are unpaused.
   * Cancellation is allowed when enabled.
      - Locked shares are forwarded to the receiver as-is (without burning).

---

## 8. Junior Tranche Redemption Limits

Accounting checks Senior admission against `minimumJrtSrtRatioBuffer` and ordinary Junior withdrawals against `minimumJrtSrtRatio`, using the applicable accounting NAVs at the time of each action. These checks do not track which Junior holder supplied the backing or how long it remains.

The admission buffer is not a permanent capital commitment or a guarantee of withdrawal capacity for other Junior holders. Junior capital that enabled a Senior deposit may subsequently exit under the applicable exit rules. For example, ignoring fees and NAV changes, Junior 300 and Senior 5,000 meet a 6% admission buffer. Adding 60 Junior permits another 1,000 Senior; withdrawing those 60 Junior leaves a 5% ratio, which ordinary withdrawals permit when `minimumJrtSrtRatio` is 5%.

Exit bands control the timing and fees of that Junior exit. A nonzero cooldown delays ordinary finalization and leaves the shares exposed to gains and losses; any permitted early exit remains subject to its fee and ratio checks. Markets without a lock in the applicable low-coverage band allow the immediate round trip, subject to other execution checks.

Matured Silo withdrawals bypass the accounting ratio restriction, while pauses and other execution checks still apply. The minimum ratio is therefore not an unconditional floor maintained after every redemption.

Separately, exit-band selection starts from unlocked Junior NAV and total Senior NAV. Stored Junior accounting NAV and the pro-rata value of locked Junior shares use the same valuation basis:

$$
\text{JuniorNAV} = \text{JuniorTVL} - \text{JuniorTVLInSilo}
$$

$$
\text{SeniorNAV} = \text{SeniorTVL}
$$

Locked Senior shares remain outstanding claims and still require Junior backing. Moving Senior shares into or out of the Silo does not itself change this coverage ratio; fees and actual redemptions can still change NAV. Section 6.1.1 then adjusts these NAVs for the new redemption request. This exit-band estimate is separate from the accounting limits described above.

---

## 9. Multiple Withdrawal Requests

### 9.1 Request Granularity

* Each redemption request is treated as a distinct lock-up entry
* Each entry has its own:

  * Share amount
  * Lock-up end timestamp

---

### 9.2 Aggregated Finalization

* The Silo Contract MAY aggregate multiple completed lock-up entries
* Finalization may redeem the sum of all eligible completed requests in a single transaction

---

### 9.3 Request Spam Prevention

To prevent request spamming, limits apply to active request slots **per tranche and receiver**:

* Up to **70** slots are available when the receiver is the caller or the share owner.
* At 70 slots, an eligible new request merges into the last request: its shares are added, and the unlock timestamp becomes the later of the existing and new timestamps. Non-empty strategy options must match the last request's options; otherwise the request reverts.
* If the receiver is neither the caller nor the share owner, a new request reverts with `ExternalReceiverRequestLimitReached` once that receiver already has **40** active slots. This check counts all of the receiver's active requests, not only third-party requests, and applies before merging.

The lower third-party limit prevents others from filling a receiver's slots and forcing their later requests into the merge path. Compatible requests with the same unlock timestamp may also merge below the 70-slot limit.


---

### 9.4 Request Finalizer Account

* A redemption request represents a **public intent** to exit the vault
* The receiver address is **recorded at request time** and **cannot be modified**
* The request has **no impact on the share exchange rate**

Based on these properties:

* The **finalization of a redemption request is permissionless**; any account MAY finalize an eligible redemption request.

---

🏁
