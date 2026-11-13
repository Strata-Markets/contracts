// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {StoredNavFixture} from "../regression/StoredNavConservation.t.sol";
import {DYSAccounting} from "../../contracts/tranches/DYSAccounting.sol";
import {MTMAccounting} from "../../contracts/tranches/MTMAccounting.sol";
import {InsuranceVault} from "../../contracts/tranches/symbiotic/InsuranceVault.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev Small independent ledger: initial capital + external flows + economic mark changes.
///      It deliberately does not copy the tranche split, projection or insurance sizing algorithms.
///      Real accounting/vault; a finite-capacity insurance mock and a controllable strategy/CDO.
contract AccountingStatefulHandler is StoredNavFixture {
    bool internal immutable mtm;
    bool internal immutable conservative;
    bool internal immutable benchmark;
    int256 public referenceFlows;
    int256 public referenceMarkPnL;
    uint256 public referenceFunded;
    uint256 public referenceDelivered;
    uint256 public referenceMinted;
    bytes public unexpectedFailure;
    uint256[14] public successes;
    uint256[14] public expectedReverts;
    uint256[14] public skips;

    constructor(bool mtm_, bool conservative_, bool benchmark_) {
        mtm = mtm_;
        conservative = conservative_;
        benchmark = benchmark_;
    }
    function _implementation() internal override returns (address) {
        if (mtm) {
            return address(new MTMAccounting(18, benchmark, true, false, true, conservative, true));
        }
        return address(new DYSAccounting(18, benchmark, true, false, true, conservative));
    }
    function _isMtm() internal view override returns (bool) { return mtm; }

    function initializePolicies() external {
        a.setFloorRate(0.01e18); // Exercise signed MTM losses, not only the zero-floor allocation policy.
        a.setUnderwriterFeeBps(0.2e18);
        a.setReserveBps(0.1e18);
    }

    /// @dev Only this selector is targeted. A failed action rolls back its entire simulated
    ///      transaction, including strategy marks, token transfers and ghost ledger writes.
    function action(uint256 kind, uint256 seed) external {
        kind %= 14;
        try this.execute(kind, seed) returns (bool performed) {
            if (performed) {
                successes[kind]++;
            } else {
                skips[kind]++;
            }
        } catch (bytes memory reason) {
            bool dust = keccak256(reason) == keccak256(abi.encodeWithSignature("Error(string)", "NavBelowMinimum"));
            bool unfunded = reason.length >= 4 && bytes4(reason) == InsuranceVault.InsufficientCoverage.selector;
            bool valuationClaim = kind == 10 && keccak256(reason)
                == keccak256(abi.encodeWithSignature("Error(string)", "InsuranceShortfallUnresolved"));
            // No generic catch-and-ignore: panics, assertions and every other error fail the run.
            if (!dust && !unfunded && !valuationClaim) {
                unexpectedFailure = reason.length == 0 ? bytes("empty revert") : reason;
                return; // Persist evidence even when Foundry is configured to tolerate handler reverts.
            }
            expectedReverts[kind]++;
        }
        verify();
    }

    function execute(uint256 kind, uint256 seed) external returns (bool) {
        require(msg.sender == address(this), "Self only");
        DYSAccounting state = DYSAccounting(address(a));
        if (kind == 0) {
            vm.warp(block.timestamp + bound(seed, 0, 2 days));
        } else if (kind == 1) {
            // A live mark can move either way without a new settled observation.
            vm.warp(block.timestamp + 1); // Different values must not claim the same observation time.
            uint256 magnitude = bound(seed >> 1, 0, live / 3);
            int256 delta = seed % 2 == 0 ? int256(magnitude) : -int256(magnitude);
            live = uint256(int256(live) + delta);
            referenceMarkPnL += delta;
        } else if (kind == 2) {
            _checkpoint();
            uint256 claim = a.insuranceAmount();
            uint256 senior = a.srtBaseNav();
            uint256 junior = a.jrtBaseNav();
            _checkpoint();
            assertEq(a.insuranceAmount(), claim, "identical checkpoint cannot allocate insurance twice");
            if (mtm && a.valuationPrice() < 1e18 && claim == 0 && a.srtPnLProjected() > 0
                && a.srtBaseNav() != senior) {
                // Valuation headroom can leave one wei for the second checkpoint, but must then stabilize.
                assertGe(a.srtBaseNav(), senior, "rounding cannot reduce Senior NAV");
                assertLe(a.srtBaseNav() - senior, 1, "valuation rounding is bounded to one wei");
                assertEq(a.jrtBaseNav() + a.srtBaseNav(), junior + senior, "rounding only transfers tranche NAV");
                senior = a.srtBaseNav();
                junior = a.jrtBaseNav();
                for (uint256 i; i < 3; ++i) {
                    _checkpoint();
                    assertEq(a.insuranceAmount(), claim, "rounding cannot allocate insurance");
                    assertEq(a.srtBaseNav(), senior, "rounding cannot accumulate in Senior");
                    assertEq(a.jrtBaseNav(), junior, "rounding cannot accumulate in Junior");
                }
            }
            assertEq(a.srtBaseNav(), senior, "identical checkpoint cannot ratchet Senior");
            assertEq(a.jrtBaseNav(), junior, "identical checkpoint cannot ratchet Junior");
        } else if (kind == 3) {
            _settle();
        } else if (kind == 4) {
            uint256 amount = bound(seed >> 1, 1, 50e18);
            _deposit(seed % 2 == 0 ? amount : 0, seed % 2 == 0 ? 0 : amount);
            referenceFlows += int256(amount);
        } else if (kind == 5) {
            _checkpoint();
            bool junior = seed % 2 == 0;
            uint256 capacity = a.maxWithdraw(junior);
            capacity = Math.min(capacity, (junior ? a.jrtBaseNav() : a.srtBaseNav()) / 100);
            capacity = Math.min(capacity, Math.min(live, settled) / 100);
            if (capacity == 0) { return false; }
            uint256 amount = bound(seed >> 1, 1, capacity);
            uint256 beforeNav = a.nav();
            uint256 beforeTokens = coverage.balanceOf(RECEIVER);
            _exit(junior ? amount : 0, junior ? 0 : amount);
            referenceFlows -= int256(beforeNav - a.nav());
            uint256 paid = coverage.balanceOf(RECEIVER) - beforeTokens;
            referenceFunded -= paid;
            referenceDelivered += paid;
        } else if (kind == 6) {
            uint128[5] memory prices = [uint128(1e18), 0.8e18, 0.95e18, 0.4e18, 0.6e18];
            uint128 price = prices[seed % prices.length];
            uint256 basis = state.srtFundNav();
            _price(price);
            if (price == 1e18) {
                assertEq(state.srtFundNav(), 0, "full repeg resets entry basis");
                assertEq(state.srtFundedGrossNav(), 0);
            } else {
                assertLe(state.srtFundNav(), basis, "price updates cannot create entry basis");
                assertEq(state.reserveBps(), 0);
                assertEq(state.feeJrtRetentionBps(), 1e18);
                assertEq(state.feeSrtRetentionBps(), 1e18);
            }
        } else if (kind == 7) {
            _checkpoint();
            bool junior = seed % 2 == 0;
            uint256 available = junior ? Math.min(a.jrtBaseNav(), state.jrtNavProjected()) : a.srtBaseNav();
            if (available < 1000) { return false; }
            uint256 amount = bound(seed >> 1, 1, available / 1000);
            uint256 reserve = a.reserveNav();
            a.accrueFee(junior, amount);
            if (!junior && a.insuranceAmount() > 0) {
                assertEq(a.reserveNav(), reserve, "insured Senior retains the whole fee");
            }
        } else if (kind == 8) {
            uint256 amount = bound(seed, 1, 100e18);
            _fund(amount);
            referenceFunded += amount;
            referenceMinted += amount;
        } else if (kind == 9) {
            _checkpoint(); // Required operationally before releasing backing for stored claims.
            uint256 surplus = vault.surplusCoverage();
            if (surplus == 0) { return false; }
            // Protection is checked independently of the withdrawal sizing helper.
            uint256 reserved = Math.mulDiv(a.insuranceAmount(), a.valuationPrice(), 1e18, Math.Rounding.Ceil);
            assertEq(surplus, Math.saturatingSub(referenceFunded, reserved));
            uint256 amount = bound(seed, 1, surplus);
            uint256 claim = a.insuranceAmount();
            vault.withdrawSurplus(amount, RECEIVER);
            referenceFunded -= amount;
            referenceDelivered += amount;
            assertEq(a.insuranceAmount(), claim, "surplus return does not cancel entitlement");
        } else if (kind == 10) {
            _checkpoint();
            uint256 claim = a.insuranceAmount();
            uint256 navBefore = a.nav();
            uint256 fundedBase = referenceFunded * 1e18 / a.valuationPrice();
            a.writeDownInsuranceClaim(fundedBase, type(uint256).max);
            assertLe(a.insuranceAmount(), claim);
            assertEq(a.nav(), navBefore, "write-down cannot create strategy assets");
        } else if (kind == 11) {
            _checkpoint();
            uint256 available = Math.min(a.reserveNav(), Math.min(live, settled));
            if (available == 0) { return false; }
            uint256 amount = bound(seed, 1, available);
            a.reduceReserve(amount, 0, 0);
            live -= amount;
            settled -= amount;
            referenceFlows -= int256(amount);
        } else if (kind == 12) {
            // Recovery of previously marked economic losses, followed by a fresh settlement.
            if (referenceMarkPnL >= 0) { return false; }
            uint256 recovery = bound(seed, 1, uint256(-referenceMarkPnL));
            live += recovery;
            referenceMarkPnL += int256(recovery);
            _settle();
        } else {
            // Operational restoration is explicit; a later depeg/depletion can suspend it again.
            uint256 retention = seed % 2 == 0 ? 0.5e18 : 1e18;
            a.setFeeRetentionBps(retention, retention);
            if (state.reserveBps() != 0.1e18) { a.setReserveBps(0.1e18); }
        }
        verify();
        return true;
    }

    function _settle() internal {
        vm.warp(block.timestamp + 1);
        settled = live;
        observed = block.timestamp;
        _checkpoint();
        assertEq(a.nav(), settled, "new settled observation is applied");
    }

    function verify() public view {
        assertEq(unexpectedFailure.length, 0, "unexpected action revert (see unexpectedFailure)");
        _assertConservation("stateful stored NAV conservation");
        assertEq(int256(live), int256(2000e18) + referenceFlows + referenceMarkPnL,
            "independent strategy capital ledger");
        assertEq(vault.fundedCoverage(), referenceFunded, "independent funding ledger");
        assertEq(coverage.balanceOf(address(vault)), referenceFunded);
        assertEq(coverage.balanceOf(RECEIVER), referenceDelivered);
        assertEq(referenceMinted, referenceFunded + referenceDelivered, "coverage token conservation");
        if (!mtm) { assertGe(a.srtPnLProjected(), 0, "DYS cannot project a loss"); }
    }
}

abstract contract AccountingStatefulBase is Test {
    AccountingStatefulHandler internal handler;
    function _config() internal pure virtual returns (bool, bool, bool);
    function setUp() public {
        (bool mtm, bool conservative, bool benchmark) = _config();
        handler = new AccountingStatefulHandler(mtm, conservative, benchmark);
        handler.setUp();
        handler.initializePolicies();
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = handler.action.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
        targetContract(address(handler));
    }
    /// @dev Use FOUNDRY_PROFILE=stateful for the committed run/depth/shrinking settings.
    function invariant_conservationAndPolicies() public view { handler.verify(); }

    function test_seededLifecycleExercisesEveryAction() public {
        handler.action(13, 0); // Restore fees.
        handler.action(7, 2e18); // Retained fee and reserve share.
        handler.action(11, 1); // Reserve withdrawal.
        handler.action(8, 100e18);
        handler.action(9, 1); // Surplus is withdrawable before any claim.
        handler.action(0, 1 hours);
        handler.action(1, 400e18 + 1); // Live loss of 200.
        handler.action(2, 0);
        handler.action(4, 20e18); // Junior deposit.
        handler.action(5, 1); // Senior exit.
        handler.action(3, 0);
        handler.action(10, 0); // No claim: write-down is an explicit no-op.
        handler.action(6, 3); // Depeg to 0.40, exhausting Junior backing.
        handler.action(10, 0); // Valuation-only coverage cannot be written off.
        handler.action(12, 100e18);
        for (uint256 i; i < 14; ++i) {
            assertGt(handler.successes(i), 0, "seeded lifecycle must exercise every action");
        }
        handler.verify();
    }
}

contract DYSConservativeStatefulTest is AccountingStatefulBase {
    function _config() internal pure override returns (bool, bool, bool) { return (false, true, true); }
}
contract DYSLiveStatefulTest is AccountingStatefulBase {
    function _config() internal pure override returns (bool, bool, bool) { return (false, false, false); }
}
contract MTMConservativeStatefulTest is AccountingStatefulBase {
    function _config() internal pure override returns (bool, bool, bool) { return (true, true, true); }
}
contract MTMLiveStatefulTest is AccountingStatefulBase {
    function _config() internal pure override returns (bool, bool, bool) { return (true, false, false); }
}
