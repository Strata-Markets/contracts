# Total Loss DoS - calculateNAVSplit reverts on 100% loss, bricking CDO permanently

**Severity:** High

## Description
Si `navT1 == 0` (perdida total del underlying), `Accounting.calculateNAVSplit()` revierte con `Loss>navT0`. Como `totalAssets()` depende de esa funcion, todo el CDO queda brickeado.

## Impact
- `totalAssets()` -> revierte
- `deposit()` / `withdraw()` / `redeem()` -> revierten
- Fondos atorados, sin camino de recuperacion

## PoC
`test/PoC/Guardian/LossDoS.t.sol` - 3 tests PASS

```bash
forge test --match-contract LossDoS -vvv
if (navT1 == 0) return (0, 0, 0);
// o clamplear: loss = min(loss, navT0)EOF
cat REPORT.md
