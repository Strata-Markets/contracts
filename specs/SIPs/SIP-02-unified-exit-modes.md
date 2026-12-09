---
SIP: 02
Title: Unified Exit Modes
Author: Strata Protocol Contributors
Status: Final
Type: Protocol
Created: 2026-12-20
Requires: SIP-01
---

# SIP-02: Unified Exit Modes and Coverage-Aware Redemption Flow

## 1. Abstract

This specification defines a **unified exit-mode process** for Tranche Vault redemptions, formalizing three distinct exit modes:

1. **SharesLock**
2. **Fee**
3. **AssetsLock**

The SIP standardizes how exit modes are selected, how **coverage-dependent parameters** are applied, and how share-level and asset-level cooldowns interact during the withdrawal and redemption lifecycle.

---

## 2. Motivation

Historically, the protocol supported two exit behaviors:

* **Fee-based exits**, applying a static redemption fee
* **Asset-level cooldowns**, delaying asset delivery after shares were burned

With the introduction of **SharesLock**, the protocol gains the ability to:

* Delay redemptions *before* shares are burned
* Apply **dynamic, coverage-aware lock-ups and fees**
* Preserve ERC-4626 invariants while improving risk management

This SIP provides a single, coherent process model governing **all exit paths**, ensuring predictable behavior and extensibility.

---

## 3. Actors

* **User**: Initiates a `withdraw` or `redeem`
* **Tranche Vault**: An ERC-4626-compliant vault (Junior or Senior)
* **SharesCooldown Contract**: Calculates share lock-up duration and fees based on coverage
* **Strategy**: Underlying asset manager (may require unstaking)

---

## 4. Coverage Input

During each ordinary `withdraw` or `redeem`, the Vault MUST update accounting and pass the request's base-asset amount to `StrataCDO.calculateExitMode(tranche, owner, baseAssetsOut)`. The CDO calculates estimated unlocked coverage after that request and supplies it to `SharesCooldown` for band selection.

* `withdraw` supplies the net requested output converted to base assets.
* `redeem` supplies the gross redeemable value of the shares before fees.
* A Junior request reduces the numerator; a Senior request reduces the denominator.
* Existing Silo holdings are excluded before the new request is applied.
* Finalization with the Silo as shares owner bypasses band selection.

See [SIP-01, Section 6.1.1](SIP-01-share-lockup-redemption.md#611-redemption-amount-used-for-band-selection) for the calculation, zero-denominator handling, and accepted approximation. The selected band can differ from the current-coverage band even within the same transaction.

---

## 5. Unified Exit Flow

### 5.1 SharesLock Exit Mode

When **SharesLock** is active:

1. The CDO passes the request-adjusted coverage to the SharesCooldown Contract
2. The SharesCooldown Contract computes:

   * Share lock-up duration
   * Redemption fee (if configured)
3. If `cooldownSeconds > 0`:

   * A nonzero Junior request must pass the unlocked-coverage floor check. Otherwise the CDO returns `CoverageBlocked` and the Vault reverts with `UnlockedCoverageLimitExceeded()`; no request is created. See [SIP-01, Section 6.1.4](SIP-01-share-lockup-redemption.md#614-minimum-coverage-for-new-junior-locks).
   * Shares are locked rather than redeemed; any request-time fee shares are burned
   * Shares are transferred to the SharesCooldown Contract
   * Lock-up metadata is recorded
4. If `cooldownSeconds == 0`:

   * Shares MAY be redeemed immediately
   * Fee logic is applied if configured

At this stage:

* When shares are locked, no assets are transferred to the receiver at request time

---

### 5.2 Fee Exit Mode

When the selected band has no share lock, the CDO uses the **Fee** exit mode. A nonzero fee from the selected coverage band takes precedence. If that band has no fee, or no SharesCooldown is configured, the CDO uses the tranche's default exit fee. The resulting fee may be zero.

Under the Fee exit mode:

1. Shares are burned immediately
2. A redemption fee is accrued
3. The fee portion:

   * Either increases Junior or Senior TVL (retention), or
   * Is transferred to the protocol reserve
4. Net assets proceed to asset delivery

The band fee is coverage-dependent; the default fee is not. A zero-fee band with a nonzero share lock retains its zero request-time band fee rather than falling back to the default fee.

---

### 5.3 Fee Accrual Rules

Fee accrual MAY occur in the following scenarios:

* A SharesLock request when its selected band specifies a fee
* Fee-only exit mode

Fee application rules:

* Fees are expressed as a percentage of redeemed shares
* Fee logic MUST be applied **before asset transfer**

---

### 5.4 Asset Delivery and Asset Lock

After shares are burned and net assets are determined:

1. The Strategy is instructed to release assets
2. If an asset-level cooldown is enabled:

   * Assets are transferred into the ERC-20 AssetCooldown contract
3. Otherwise:

   * Assets are transferred directly to the receiver

Asset-level cooldowns are **independent of SharesLock** and MAY be applied in combination when configured.

---

### 5.5 Mandatory Unstaking

If the Strategy MUST return an unstaked asset (e.g., USDe):

1. The Strategy initiates the unstaking process
2. The protocol enforces the mandatory unstaking cooldown
3. Assets are transferred only after unstaking finalization

This process is orthogonal to both SharesLock and AssetsLock and MUST always be honored.

---

## 6. Backward Compatibility

* Existing Fee and AssetsLock flows remain valid
* SharesLock is opt-in via protocol configuration
* The two-argument exit-mode query remains available for current-coverage queries.
* Execution uses the amount-aware overload, while previews and maxima retain their existing calculations. Integrators must account for the quoting limitations described in [SIP-01, Section 6.1.3](SIP-01-share-lockup-redemption.md#613-quotes-and-compatibility).

---
