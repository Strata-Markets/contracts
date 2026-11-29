# #24 - ERC4626 Share Inflation via Donation to Strategy

**Severity:** High

**Description:**
Tranche._decimalsOffset() = 18 - underlyingDecimals.
Con asset 18 decimales = 0. Sin virtual shares.

Tranche.totalAssets() -> CDO -> Accounting -> strategy.totalAssets()
strategy.totalAssets() se puede inflar donando directo al Strategy.

**Attack:**
1. Atacante deposita 1 wei -> 1 share
2. Dona 1000 ether al Strategy
3. Victima deposita 100 ether -> shares = 100 * 1 / (1000 ether + 1) = 0

**PoC:** test/PoC_24_Inflation.t.sol - PASS
Victim shares: 0

**Fix:**
function _decimalsOffset() internal view override returns (uint8) { return 6; }
