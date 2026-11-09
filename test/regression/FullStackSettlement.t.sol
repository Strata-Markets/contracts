// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {RoundTripStackBase} from "../PoC/Cyfrin/SeniorRoundTripProjection.t.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Tranche} from "../../contracts/tranches/Tranche.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {IStrataCDO} from "../../contracts/tranches/interfaces/IStrataCDO.sol";
import {InsuranceVault} from "../../contracts/tranches/symbiotic/InsuranceVault.sol";
import {IInsuranceVault} from "../../contracts/tranches/symbiotic/interfaces/IInsuranceVault.sol";
import {IInsuranceMiddleware} from "../../contracts/tranches/symbiotic/interfaces/IInsuranceMiddleware.sol";
import {MockInsurancePool} from "../symbiotic/mocks/MockInsurancePool.sol";
import {MockERC20} from "../../contracts/test/MockERC20.sol";
import {RiskPremiumStatic} from "../../contracts/tranches/accounting/premium/RiskPremiumStatic.sol";
import {RiskPremiumPower} from "../../contracts/tranches/accounting/premium/RiskPremiumPower.sol";
import {UD60x18} from "@prb/math/src/ud60x18/ValueType.sol";

/// @notice FLOW-03: real user entry/exit paths through Tranche, CDO and accounting.
/// @dev Controllable strategy for DYS/MTM pricing; production Saturn conversion is tested separately.
abstract contract FullStackSettlementBase is RoundTripStackBase {
    DYSAccounting a;
    function _mtm() internal pure virtual returns (bool);
    function _conservative() internal pure virtual returns (bool);
    function _liveTranche(string memory name) internal override returns (Tranche) {
        return Tranche(address(new ERC1967Proxy(address(new Tranche(_conservative())),
            abi.encodeWithSelector(Tranche.initialize.selector, address(this), address(acm), name, name,
                IERC20(address(token)), IStrataCDO(address(cdo))))));
    }
    function setUp() public {
        vm.warp(1_750_000_000);
        address impl = _mtm()
            ? address(new MTMAccounting(18, false, true, false, true, _conservative(), true))
            : address(new DYSAccounting(18, false, false, false, true, _conservative()));
        a = DYSAccounting(_deploy(impl, 50_000_000_000, 100_000_000_000, 3650 days));
        a.setRiskModel(new RiskPremiumStatic(UD60x18.wrap(0.5e18)));
        _deposit(jrt, alice, 1000e18);
        _deposit(srt, bob, 1000e18);
    }
    function _identity() internal view {
        assertEq(a.jrtBaseNav() + a.srtBaseNav() + a.reserveNav() + a.underwriterFeeNav(), a.nav() + a.insuranceAmount());
    }
    function _fourOperations(Tranche t) internal {
        uint256 quote = t.previewDeposit(100e18);
        assertGt(t.maxDeposit(carol), 100e18);
        assertEq(_deposit(t, carol, 100e18), quote);
        uint256 strategyCash = token.balanceOf(address(strategy));
        uint256 assets = t.previewMint(50e18);
        assertGe(t.maxMint(carol), 50e18);
        token.mint(carol, assets);
        vm.startPrank(carol);
        token.approve(address(t), assets);
        uint256 spent = t.mint(50e18, carol);
        vm.stopPrank();
        assertEq(spent, assets);
        assertEq(token.balanceOf(address(strategy)) - strategyCash, assets);
        uint256 sharesBefore = t.balanceOf(carol);
        uint256 cash = token.balanceOf(carol);
        uint256 required = t.previewWithdraw(10e18);
        assertGe(t.maxWithdraw(carol), 10e18);
        vm.prank(carol);
        assertEq(t.withdraw(10e18, carol, carol), required);
        assertEq(t.balanceOf(carol), sharesBefore - required);
        assertEq(token.balanceOf(carol) - cash, 10e18);
        uint256 shares = t.balanceOf(carol) / 2;
        assertGe(t.maxRedeem(carol), shares);
        uint256 net = t.previewRedeem(shares);
        cash = token.balanceOf(carol);
        vm.prank(carol);
        assertEq(t.redeem(shares, carol, carol), net);
        assertEq(token.balanceOf(carol) - cash, net);
        _identity();
    }
    function test_allFourOperationsBothTranchesAtPar() public {
        _fourOperations(jrt);
        _fourOperations(srt);
        assertEq(token.balanceOf(address(strategy)), a.nav());
    }
    function test_projectionPricingAndExecution() public {
        vm.warp(block.timestamp + 1 days);
        if (_mtm()) {
            token.mint(address(strategy), 40e18);
            strategy.setTotalAssets(2040e18);
        }
        _poke();
        (uint256 jl, uint256 sl, uint256 js, uint256 ss) = a.totalAssetsLiveAndSettled();
        assertEq(srt.totalAssetsDepositable(), _conservative() && ss > sl ? ss : sl);
        assertEq(srt.totalAssetsRedeemable(), _conservative() && ss < sl ? ss : sl);
        assertEq(jrt.totalAssetsDepositable(), _conservative() && js > jl ? js : jl);
        assertEq(jrt.totalAssetsRedeemable(), _conservative() && js < jl ? js : jl);
        _fourOperations(jrt);
        _fourOperations(srt);
    }
    /// @dev Dynamic allocation premiums use reconstructed NAV, not the projection being allocated.
    function _dynamicPremiumDepositQuoteAtCheckpoint() internal {
        a.setRiskModel(new RiskPremiumPower(UD60x18.wrap(0.2e18), UD60x18.wrap(0.2e18), UD60x18.wrap(0.3e18)));
        vm.warp(block.timestamp + 1 days);
        token.mint(address(strategy), 40e18);
        strategy.setTotalAssets(2040e18);
        uint256 quote = jrt.previewDeposit(100e18);
        uint256 previewJunior = jrt.totalAssetsDepositable();
        for (uint256 i; i < 4; ++i) {
            _poke();
            assertEq(a.jrtNavProjected(), previewJunior, "checkpoint stores the previewed split");
            assertEq(jrt.previewDeposit(100e18), quote, "identical checkpoints preserve the deposit quote");
            _identity();
        }
        assertEq(_deposit(jrt, carol, 100e18), quote, "execution matches the original preview");
        _identity();
        _fourOperations(jrt);
        _fourOperations(srt);
    }
    function _dynamicPremiumAcrossMarks(bool depeg) internal {
        a.setRiskModel(new RiskPremiumPower(UD60x18.wrap(0.2e18), UD60x18.wrap(0.2e18), UD60x18.wrap(0.3e18)));
        a.setFloorRate(0.01e18);
        if (depeg) {
            cdo.setValuationKeeper(address(this));
            cdo.setValuationPrice(0.9e18);
            cdo.setActionStates(address(jrt), true, true);
            cdo.setActionStates(address(srt), true, true);
        }
        uint256[4] memory marks = [uint256(1980e18), 2000e18, 2040e18, 1990e18];
        for (uint256 i; i < marks.length; ++i) {
            vm.warp(block.timestamp + 1 hours);
            strategy.setTotalAssets(marks[i]);
            uint256 juniorQuote = jrt.previewDeposit(100e18);
            uint256 seniorQuote = srt.previewDeposit(100e18);
            for (uint256 j; j < 3; ++j) {
                _poke();
                assertEq(jrt.previewDeposit(100e18), juniorQuote, "Junior quote stable across marks");
                assertEq(srt.previewDeposit(100e18), seniorQuote, "Senior quote stable across marks");
                _identity();
            }
        }
        _fourOperations(jrt);
        _fourOperations(srt);
    }
    function test_exitFeesSplitBetweenReserveAndRetainedNav() public {
        cdo.setTwoStepConfigManager(address(this));
        cdo.setExitFees(0.01e18, 0.01e18);
        a.setFeeRetentionBps(0.5e18, 0.5e18);
        for (uint256 i; i < 2; ++i) {
            uint256 snapshot = vm.snapshotState();
            Tranche t = i == 0 ? jrt : srt;
            address user = i == 0 ? alice : bob;
            assertEq(t.previewRedeem(100e18), 99e18);
            uint256 cash = token.balanceOf(user);
            vm.prank(user);
            t.redeem(100e18, user, user);
            assertEq(token.balanceOf(user) - cash, 99e18);
            assertEq(a.reserveNav(), 0.5e18);
            assertEq(i == 0 ? a.jrtBaseNav() : a.srtBaseNav(), 900.5e18, "half the fee retained for remaining holders");
            uint256 required = t.previewWithdraw(10e18);
            cash = token.balanceOf(user);
            vm.prank(user);
            assertEq(t.withdraw(10e18, user, user), required);
            assertEq(token.balanceOf(user) - cash, 10e18);
            assertGt(a.reserveNav(), 0.5e18);
            _identity();
            assertTrue(vm.revertToState(snapshot));
        }
    }
    function test_zeroAssetOperationsRevertAtomically() public {
        uint256 supply = srt.totalSupply();
        vm.startPrank(bob);
        vm.expectRevert(bytes4(keccak256("ZeroAmount()")));
        srt.deposit(0, bob);
        vm.expectRevert(bytes4(keccak256("ZeroAmount()")));
        srt.withdraw(0, bob, bob);
        vm.stopPrank();
        assertEq(srt.totalSupply(), supply);
        assertEq(a.nav(), 2000e18);
    }
    /// @dev KT-001: maximum views omit reserve fee booking at the Junior coverage boundary.
    function test_knownMaximumLimitationFeeBookingCanRejectJuniorMaximum() public {
        a.setMinimumJrtSrtRatioBuffer(0.95e18);
        a.setMinimumJrtSrtRatio(0.95e18);
        cdo.setTwoStepConfigManager(address(this));
        cdo.setExitFees(0.01e18, 0.01e18);
        a.setFeeRetentionBps(0.5e18, 0.5e18);
        uint256 maximum = jrt.maxWithdraw(alice);
        assertEq(maximum, 50e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(bytes4(keccak256("WithdrawalCapReached(address)")), address(jrt)));
        jrt.withdraw(maximum, alice, alice);
        assertEq(a.jrtBaseNav(), 1000e18, "failed maximum rolls back fee booking");
        assertEq(a.reserveNav(), 0);
        vm.prank(alice);
        jrt.withdraw(49e18, alice, alice);
        _identity();
    }
    function test_subminimumResidualSupplyReverts() public {
        a.setMinimumJrtSrtRatio(0);
        uint256 shares = srt.totalSupply() - 0.05e18;
        assertLe(shares, srt.maxRedeem(bob));
        vm.prank(bob);
        vm.expectRevert(bytes4(keccak256("MinSharesViolation()")));
        srt.redeem(shares, bob, bob);
        assertEq(srt.totalSupply(), 1000e18);
        _identity();
    }
    function test_insuredRedemptionPaysSeparateSixDecimalCoverage() public {
        MockInsurancePool pool = new MockInsurancePool();
        pool.setCapacity(10_000e18);
        MockERC20 usdc = new MockERC20("COVER", 6);
        InsuranceVault vault = InsuranceVault(address(new ERC1967Proxy(address(new InsuranceVault()),
            abi.encodeCall(InsuranceVault.initialize, (address(this), address(acm),
                IStrataCDO(address(cdo)), address(usdc))))));
        cdo.setInsuranceConfig(IInsuranceMiddleware(address(pool)), IInsuranceVault(address(vault)));
        acm.grantRole(keccak256("RESERVE_MANAGER_ROLE"), address(this));
        if (_mtm()) { strategy.setEpochDuration(0); }
        vm.warp(block.timestamp + 1);
        vm.prank(address(strategy));
        token.transfer(address(0xdead), 1500e18);
        strategy.updateTotalAssets(500e18);
        _poke();
        uint256 claim = a.insuranceAmount();
        uint256 shares = 100e18;
        uint256 gross = srt.previewRedeem(shares);
        uint256 insured = gross * claim / a.srtBaseNav();
        uint256 coverageOut = insured / 1e12;
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(bytes4(keccak256("InsufficientCoverage(uint256,uint256)")), coverageOut, 0));
        srt.redeem(shares, bob, bob);
        assertEq(a.insuranceAmount(), claim, "unfunded exit rolls claim back");
        uint256 funding = (claim + 1e12 - 1) / 1e12;
        usdc.mint(address(this), funding);
        usdc.approve(address(cdo), funding);
        cdo.fundInsuranceClaim(address(usdc), funding);
        uint256 fundedSnapshot = vm.snapshotState();
        uint256 withdrawShares = srt.previewWithdraw(gross);
        uint256 withdrawCash = token.balanceOf(bob);
        vm.prank(bob);
        assertEq(srt.withdraw(gross, bob, bob), withdrawShares);
        assertEq(token.balanceOf(bob) - withdrawCash, gross - insured);
        assertEq(usdc.balanceOf(bob), coverageOut);
        assertEq(a.insuranceAmount(), claim - insured);
        _identity();
        assertTrue(vm.revertToState(fundedSnapshot));
        uint256 cash = token.balanceOf(bob);
        uint256 navBefore = a.nav();
        vm.prank(bob);
        srt.redeem(shares, bob, bob);
        assertEq(token.balanceOf(bob) - cash, gross - insured, "strategy pays only uncovered base slice");
        assertEq(usdc.balanceOf(bob), coverageOut, "vault converts base claim to six-decimal coverage");
        assertEq(a.nav(), navBefore - (gross - insured));
        assertEq(a.insuranceAmount(), claim - insured);
        assertEq(vault.fundedCoverage(), funding - coverageOut);
        assertEq(token.balanceOf(address(strategy)), a.nav());
        _identity();
    }
}

contract DYSLiveFullStackTest is FullStackSettlementBase {
    function _mtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return false; }
}
contract DYSConservativeFullStackTest is FullStackSettlementBase {
    function _mtm() internal pure override returns (bool) { return false; }
    function _conservative() internal pure override returns (bool) { return true; }
}
contract MTMLiveFullStackTest is FullStackSettlementBase {
    function test_dynamicPremiumPreservesMtmDepositQuoteAtCheckpoint() public { _dynamicPremiumDepositQuoteAtCheckpoint(); }
    function test_dynamicPremiumAcrossGainLossRecovery() public { _dynamicPremiumAcrossMarks(false); }
    function test_dynamicPremiumAcrossGainLossRecoveryDuringDepeg() public { _dynamicPremiumAcrossMarks(true); }
    function _mtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure override returns (bool) { return false; }
}
contract MTMConservativeFullStackTest is FullStackSettlementBase {
    function test_dynamicPremiumPreservesMtmDepositQuoteAtCheckpoint() public { _dynamicPremiumDepositQuoteAtCheckpoint(); }
    function test_dynamicPremiumAcrossGainLossRecovery() public { _dynamicPremiumAcrossMarks(false); }
    function test_dynamicPremiumAcrossGainLossRecoveryDuringDepeg() public { _dynamicPremiumAcrossMarks(true); }
    function _mtm() internal pure override returns (bool) { return true; }
    function _conservative() internal pure override returns (bool) { return true; }
}
