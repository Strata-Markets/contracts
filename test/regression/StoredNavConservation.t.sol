// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {IAccounting} from "../../contracts/tranches/interfaces/IAccounting.sol";
import {IStrataCDO} from "../../contracts/tranches/interfaces/IStrataCDO.sol";
import {IStrategy} from "../../contracts/tranches/interfaces/IStrategy.sol";
import {IAprPairFeed} from "../../contracts/tranches/interfaces/IAprPairFeed.sol";
import {AccessControlManager} from "../../contracts/governance/AccessControlManager.sol";
import {RiskPremiumStatic} from "../../contracts/tranches/accounting/premium/RiskPremiumStatic.sol";
import {UD60x18} from "@prb/math/src/ud60x18/ValueType.sol";
import {InsuranceVault} from "../../contracts/tranches/symbiotic/InsuranceVault.sol";
import {MockInsurancePool} from "../symbiotic/mocks/MockInsurancePool.sol";
import {MockERC20} from "../../contracts/test/MockERC20.sol";

interface IConservationAccounting is IAccounting {
    function jrtBaseNav() external view returns (uint256);
    function srtBaseNav() external view returns (uint256);
    function reserveNav() external view returns (uint256);
    function underwriterFeeNav() external view returns (uint256);
    function insuranceAmount() external view returns (uint256);
    function srtPnLProjected() external view returns (int256);
    function setRiskModel(RiskPremiumStatic model) external;
    function setFeeRetentionBps(uint256 junior, uint256 senior) external;
    function setReserveBps(uint256 rate) external;
    function setFloorRate(uint256 rate) external;
}

/// @notice ACC-01: exact stored conservation, independently of live/effective NAV views.
/// @dev Real accounting proxies and InsuranceVault; this fixture acts as CDO, APR feed and
///      controllable strategy. It tests accounting hooks, not Tranche pricing/permission checks.
abstract contract StoredNavFixture is Test {
    IConservationAccounting internal a;
    InsuranceVault internal vault;
    MockInsurancePool internal pool;
    MockERC20 internal coverage;
    uint256 internal settled;
    uint256 internal live;
    uint256 internal observed;
    uint256 internal reportedRate = 1e18;
    address internal constant RECEIVER = address(0xB0B);

    function _implementation() internal virtual returns (address);
    function _isMtm() internal pure virtual returns (bool);
    function _navDecimals() internal view virtual returns (uint256) { return 18; }
    function _initialCapital() internal view virtual returns (uint256) { return 1000 * 10 ** _navDecimals(); }

    function accounting() external view returns (IAccounting) { return a; }
    function baseAssetDecimals() external view returns (uint256) { return _navDecimals(); }
    function strategy() external view returns (IStrategy) { return IStrategy(address(this)); }
    function getRate() external view returns (uint256) { return reportedRate; }
    function totalStrategyAssets() external view returns (uint256) { return live; }
    function totalStrategyAssets(uint256, uint256) external view returns (uint256) { return settled; }
    function totalStrategyAssetsSnapshot(uint256 latest, uint256 anchor)
        external view virtual returns (uint256, uint256, uint256, uint256)
    {
        return (observed > anchor ? settled : latest, observed > anchor ? observed : anchor, live, block.timestamp);
    }
    function latestRoundData() external view virtual returns (IAprPairFeed.TRound memory) {
        return IAprPairFeed.TRound(100_000_000_000, 200_000_000_000, uint64(block.timestamp), 1);
    }

    function setUp() public {
        vm.warp(100 days);
        observed = block.timestamp;
        AccessControlManager acm = new AccessControlManager(address(this));
        acm.grantRole(keccak256("UPDATER_STRAT_CONFIG_ROLE"), address(this));
        a = IConservationAccounting(address(new ERC1967Proxy(_implementation(),
            abi.encodeWithSignature("initialize(address,address,address,address)",
                address(this), address(acm), address(this), address(this)))));
        _assertConservation("initialize");
        a.setRiskModel(new RiskPremiumStatic(UD60x18.wrap(0.5e18)));
        _assertConservation("risk model");
        pool = new MockInsurancePool();
        pool.setCapacity(100_000e18);
        a.setInsurancePool(pool);
        _assertConservation("insurance pool");
        coverage = new MockERC20("COVER", 18);
        vault = InsuranceVault(address(new ERC1967Proxy(address(new InsuranceVault()),
            abi.encodeCall(InsuranceVault.initialize,
                (address(this), address(acm), IStrataCDO(address(this)), address(coverage))))));
        _deposit(_initialCapital(), _initialCapital());
    }

    function _assertConservation(string memory step) internal view {
        assertEq(a.jrtBaseNav() + a.srtBaseNav() + a.reserveNav() + a.underwriterFeeNav(),
            a.nav() + a.insuranceAmount(), step);
    }

    function _checkpoint() internal {
        a.updateAccounting();
        _assertConservation("checkpoint");
    }

    function _deposit(uint256 junior, uint256 senior) internal {
        _checkpoint();
        settled += junior + senior;
        live += junior + senior;
        a.updateBalanceFlow(junior, 0, senior, 0);
        _assertConservation("deposit");
    }

    function _exit(uint256 junior, uint256 senior) internal {
        _checkpoint();
        uint256 navBefore = a.nav();
        uint256 claimBefore = a.insuranceAmount();
        uint256 insured = a.updateBalanceFlow(0, junior, 0, senior);
        _assertConservation("exit accounting");
        uint256 strategyOut = junior + senior - insured;
        settled -= strategyOut;
        live -= strategyOut;
        assertEq(navBefore - a.nav(), strategyOut, "only strategy slice reduces nav");
        assertEq(claimBefore - a.insuranceAmount(), insured, "claim consumed by exit");
        if (insured > 0) {
            uint256 tokens = insured * a.valuationPrice() / 1e18;
            uint256 held = coverage.balanceOf(address(vault));
            uint256 received = coverage.balanceOf(RECEIVER);
            vault.payCoverage(tokens, RECEIVER);
            assertEq(held - coverage.balanceOf(address(vault)), tokens, "coverage tokens leave vault");
            assertEq(coverage.balanceOf(RECEIVER) - received, tokens, "recipient coverage payout");
            assertEq(vault.fundedCoverage(), coverage.balanceOf(address(vault)), "funded token balance");
            _assertConservation("coverage payout");
        }
    }

    function _reconcile(uint256 value) internal {
        vm.warp(block.timestamp + 1 days);
        settled = value;
        live = value;
        observed = block.timestamp;
        _checkpoint();
        assertEq(a.nav(), value, "settled observation applied");
    }

    function _price(uint128 value) internal {
        a.setValuationPrice(value);
        _assertConservation("valuation update");
    }

    function _fund(uint256 amount) internal {
        uint256 navBefore = a.nav();
        uint256 claimBefore = a.insuranceAmount();
        coverage.mint(address(this), amount);
        coverage.transfer(address(vault), amount);
        _assertConservation("coverage transfer");
        vault.recordFunding(address(coverage), amount);
        _assertConservation("coverage funding");
        assertEq(a.nav(), navBefore, "funding is not strategy capital");
        assertEq(a.insuranceAmount(), claimBefore, "funding does not create entitlement");
        assertEq(vault.fundedCoverage(), coverage.balanceOf(address(vault)), "funding token balance");
    }

}

abstract contract StoredNavConservationBase is StoredNavFixture {
    function test_depositsExitsFeesAndReconciliation() public {
        a.setFeeRetentionBps(0.5e18, 0.5e18);
        _assertConservation("fee retention");
        a.setReserveBps(0.1e18);
        _assertConservation("performance fee setting");
        a.setUnderwriterFeeBps(0.1e18);
        _assertConservation("underwriter fee setting");
        vm.warp(block.timestamp + 12 hours);
        if (_isMtm()) { live += 80e18; }
        _checkpoint();
        assertGt(a.srtPnLProjected(), 0, "exercise projection");
        _deposit(111e18, 77e18);
        a.accrueFee(true, 2e18);
        _assertConservation("Junior fee");
        a.accrueFee(false, 2e18);
        _assertConservation("Senior fee");
        _exit(13e18, 17e18);
        _reconcile(settled + 150e18);
        assertGt(a.underwriterFeeNav(), 0, "exercise accrued underwriter fee");
        uint256 fee = a.underwriterFeeNav();
        a.reduceUnderwriterFee(fee);
        settled -= fee;
        live -= fee;
        _assertConservation("underwriter fee payment");
        uint256 reserveOut = a.reserveNav() / 2;
        a.reduceReserve(reserveOut, 0, 0);
        settled -= reserveOut;
        live -= reserveOut;
        _assertConservation("reserve payment");
        _checkpoint(); // Same-block checkpoint after both payouts.
        _reconcile(settled - 50e18);
        _reconcile(settled + 50e18);
    }

    function test_valuationFundingExitAndRecovery() public {
        _price(0.4e18);
        assertGt(a.insuranceAmount(), 0, "exercise valuation claim");
        _fund(a.insuranceAmount()); // Deliberately fund surplus as well as current USD need.
        _exit(0, 100e18);
        _price(0.3e18);
        _price(0.8e18);
        _price(1e18);
        _checkpoint();
        uint256 surplus = vault.surplusCoverage();
        assertGt(surplus, 0, "recovery releases funded surplus");
        uint256 before = coverage.balanceOf(RECEIVER);
        vault.withdrawSurplus(surplus, RECEIVER);
        assertEq(coverage.balanceOf(RECEIVER) - before, surplus, "surplus returned");
        assertEq(vault.fundedCoverage(), coverage.balanceOf(address(vault)), "remaining funding");
        _assertConservation("surplus withdrawal");
    }

    function test_realizedClaimWriteDownAndGainRecovery() public {
        _reconcile(500e18);
        uint256 claim = a.insuranceAmount();
        assertGt(claim, 0, "loss exceeds Junior");
        _fund(claim / 2);
        uint256 writtenDown = a.writeDownInsuranceClaim(vault.fundedCoverage(), claim);
        assertGt(writtenDown, 0, "exercise write-down");
        _assertConservation("insurance write-down");
        _checkpoint();
        _exit(0, 20e18);
        uint256 remainingClaim = a.insuranceAmount();
        _reconcile(settled + 100e18);
        assertLt(a.insuranceAmount(), remainingClaim, "gain unwinds realized claim");
    }

    function test_projectionOscillationAndSameBlockUpdates() public {
        a.setFloorRate(0.01e18);
        _assertConservation("enable loss floor");
        vm.warp(block.timestamp + 6 hours);
        if (_isMtm()) { live = 1900e18; }
        _checkpoint();
        if (_isMtm()) {
            assertLt(a.srtPnLProjected(), 0, "exercise signed loss projection");
            live = 2100e18;
        }
        _checkpoint();
        _checkpoint();
        _reconcile(2020e18);
        _checkpoint();
    }

    function test_depegDepositsFeesAndExits() public {
        _price(0.8e18);
        assertEq(a.insuranceAmount(), 0, "Junior covers this depeg");
        _deposit(50e18, 100e18);
        // Model the operator restoring reserve-bound fees after the automatic shutdown.
        a.setFeeRetentionBps(0.5e18, 0.5e18);
        _assertConservation("depeg fee configuration");
        a.accrueFee(false, 4e18);
        _assertConservation("Senior effective-NAV fee");
        a.accrueFee(true, 4e18);
        _assertConservation("Junior depeg fee");
        _exit(10e18, 50e18);
        _price(0.95e18);
        _price(0.8e18);
        _price(1e18);
    }

    function test_reconciliationFollowedByNewerLiveObservation() public {
        vm.warp(block.timestamp + 1 days);
        observed = block.timestamp;
        settled = 2100e18;
        vm.warp(block.timestamp + 1 hours);
        live = 2120e18;
        _checkpoint();
        assertEq(a.nav(), settled, "second pass does not settle live mark");
        _checkpoint();
        _reconcile(2120e18);
    }

    function testFuzz_flowSequence(uint96 juniorIn, uint96 seniorIn, uint32 elapsed) public {
        uint256 junior = bound(uint256(juniorIn), 1, 1000e18);
        uint256 senior = bound(uint256(seniorIn), 1, 1000e18);
        vm.warp(block.timestamp + bound(uint256(elapsed), 1, 7 days));
        _deposit(junior, senior);
        _exit(junior / 2, senior / 2);
        _reconcile(settled + 10e18);
    }
}

contract DYSStoredNavConservationTest is StoredNavConservationBase {
    function _implementation() internal override returns (address) {
        return address(new DYSAccounting(18, false, true, false, true, true));
    }
    function _isMtm() internal pure override returns (bool) { return false; }
}

contract MTMStoredNavConservationTest is StoredNavConservationBase {
    function _implementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, true, true));
    }
    function _isMtm() internal pure override returns (bool) { return true; }
}

contract DYSLiveStoredNavConservationTest is StoredNavConservationBase {
    function _implementation() internal override returns (address) {
        return address(new DYSAccounting(18, false, true, false, true, false));
    }
    function _isMtm() internal pure override returns (bool) { return false; }
}

contract MTMLiveStoredNavConservationTest is StoredNavConservationBase {
    function _implementation() internal override returns (address) {
        return address(new MTMAccounting(18, false, true, false, true, false, true));
    }
    function _isMtm() internal pure override returns (bool) { return true; }
}
