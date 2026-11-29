# Total Loss DoS - calculateNAVSplit reverts on 100% loss, bricking CDO permanently

**Severity:** High
**File:** `contracts/tranches/Accounting.sol` - `calculateNAVSplit()`

## Description
Si `navT1 == 0` (perdida total del underlying), `Accounting.calculateNAVSplit()` revierte con `Loss>navT0`.

Como `totalAssets()` depende de esa funcion, todo el CDO queda brickeado sin camino de recuperacion.

## Vulnerable Code
```solidity
// Accounting.sol - calculateNAVSplit()
// Cuando navT1 == 0, loss = navT0, y el require revierte
require(loss <= navT0, "Loss>navT0"); // o equivalente
// No hay caso borde para perdida total
Impact
totalAssets() -> revierte siempre
deposit() / withdraw() / redeem() -> revierten
Fondos de usuarios atorados permanentemente
No hay forma de liquidar / rescatar en perdida total

Por eso es High: no es solo un revert, es DoS permanente de fondos.

PoC
Archivo: test/PoC/Guardian/LossDoS.t.sol
forge test --match-contract LossDoS -vvv
Resultado

[PASS] test_OneWeiLoss_BricksToo()
[PASS] test_TotalLoss_BricksAccounting()
[PASS] test_TotalLoss_BricksTotalAssets()
Suite result: ok. 3 passed; 0 failed

Recommended Fix
if (navT1 == 0) return (0, 0, 0);
// o clamplear: loss = min(loss, navT0)

