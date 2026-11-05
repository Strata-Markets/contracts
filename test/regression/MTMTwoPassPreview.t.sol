// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test, console} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {AccessControlManager} from "../../contracts/governance/AccessControlManager.sol";
import {IStrataCDO} from "../../contracts/tranches/interfaces/IStrataCDO.sol";
import {IStrategy} from "../../contracts/tranches/interfaces/IStrategy.sol";
import {IAprPairFeed} from "../../contracts/tranches/interfaces/IAprPairFeed.sol";
import {RiskPremiumStatic} from
    "../../contracts/tranches/accounting/premium/RiskPremiumStatic.sol";
import {UD60x18} from "@prb/math/src/ud60x18/ValueType.sol";

/// @notice Regression checks for two-pass preview and execution parity.
contract MTMTwoPassPreviewTest is Test {
    MTMAccounting a;
    uint256 settled;
    uint256 live;
    uint256 observed;
    uint256 rate = 1e18;
    int64 targetApr;
    int64 baseApr;

    function latestRoundData() external view returns (IAprPairFeed.TRound memory) {
        return IAprPairFeed.TRound({
            aprTarget: targetApr,
            aprBase: baseApr,
            updatedAt: uint64(block.timestamp),
            answeredInRound: 1
        });
    }

    function strategy() external view returns (IStrategy) {
        return IStrategy(address(this));
    }

    function getRate() external view returns (uint256) {
        return rate;
    }

    function totalStrategyAssets() external view returns (uint256) {
        return live;
    }

    function totalStrategyAssets(uint256, uint256) external view returns (uint256) {
        return settled;
    }

    function totalStrategyAssetsSnapshot(uint256 latest, uint256 anchor)
        external
        view
        returns (uint256, uint256, uint256, uint256)
    {
        return (
            observed > anchor ? settled : latest,
            observed > anchor ? observed : anchor,
            live,
            block.timestamp
        );
    }

    function _deploy(bool rates, bool mtm) internal {
        vm.warp(100 days);
        observed = block.timestamp;
        AccessControlManager acm = new AccessControlManager(address(this));
        acm.grantRole(keccak256("UPDATER_STRAT_CONFIG_ROLE"), address(this));
        a = MTMAccounting(
            address(
                new ERC1967Proxy(
                    address(new MTMAccounting(18, false, true, rates, false, true, mtm)),
                    abi.encodeWithSelector(
                        MTMAccounting.initialize.selector,
                        address(this),
                        address(acm),
                        IStrataCDO(address(this)),
                        IAprPairFeed(address(this))
                    )
                )
            )
        );
        a.setRiskModel(new RiskPremiumStatic(UD60x18.wrap(0.5e18)));
        settled = 2000e18;
        live = settled;
        a.updateBalanceFlow(1000e18, 0, 1000e18, 0);
    }

    function _publish(uint256 first, uint256 second) internal {
        vm.warp(block.timestamp + 1 days);
        observed = block.timestamp;
        settled = first;
        live = first;
        vm.warp(block.timestamp + 1 hours);
        live = second;
    }

    function _compare() internal returns (uint256 preview, uint256 actual) {
        uint256 juniorPreview;
        uint256 reservePreview;
        (juniorPreview, preview, reservePreview) = a.totalAssets();
        (, uint256 combined,,) = a.totalAssetsLiveAndSettled();
        assertEq(preview, combined);
        a.updateAccounting();
        actual = a.srtBaseNav();
        (uint256 juniorAfter,, uint256 reserveAfter) = a.totalAssets();
        assertApproxEqAbs(juniorPreview, juniorAfter, 1, "Junior preview matches execution");
        assertEq(reservePreview, reserveAfter, "reserve preview matches execution");
        console.log("Senior preview / execution", preview, actual);
        assertEq(
            a.jrtBaseNav() + a.srtBaseNav() + a.reserveNav() + a.underwriterFeeNav(),
            a.nav() + a.insuranceAmount(),
            "stored identity"
        );
    }

    function test_rateCheckpointRefreshedInSecondPassPreview() public {
        _deploy(true, true);
        _publish(2100e18, 2120e18);
        rate = 1.1e18;
        (uint256 preview, uint256 actual) = _compare();
        assertApproxEqAbs(preview, actual, 1, "preview matches execution");
        assertEq(a.strategyRate(), rate);
    }

    function test_disabledMtmRespectedInTwoPassPreview() public {
        _deploy(false, false);
        _publish(2100e18, 2120e18);
        (uint256 preview, uint256 actual) = _compare();
        assertApproxEqAbs(preview, actual, 1, "preview matches execution");
        assertEq(a.srtPnLProjected(), 0);
    }

    function test_disabledMtmUsesFreshAprIndexesInSecondPass() public {
        targetApr = 80_000_000_000;
        baseApr = 100_000_000_000;
        _deploy(false, false);
        a.setReserveBps(0.1e18);
        _publish(2100e18, 2120e18);
        (uint256 preview, uint256 actual) = _compare();
        assertApproxEqAbs(preview, actual, 1, "APR starts at the reconciliation checkpoint");
        assertGt(a.srtPnLProjected(), 0, "APR projection remains enabled");
    }

    function test_floorRolloverRefreshedInSecondPassPreview() public {
        _deploy(false, true);
        a.setFloorRate(0.01e18);
        _publish(1980e18, 1900e18);
        (uint256 preview, uint256 actual) = _compare();
        assertApproxEqAbs(preview, actual, 1, "preview matches execution");
    }
}
