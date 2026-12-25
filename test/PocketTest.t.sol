// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.34;

import {Vm} from "forge-std/Vm.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

import {ILoanRegistry} from "../src/interfaces/ILoanRegistry.sol";
import {PocketUpgradeable} from "../src/pocket/PocketUpgradeable.sol";
import {WhitelistAccessedUpgradeable} from "../src/whitelist/WhitelistAccessedUpgradeable.sol";

import {PipelineTestSetUp} from "./PipelineTestSetUp.t.sol";

contract PocketTest is PipelineTestSetUp {
    uint256 constant LOAN = 3;
    uint256 constant SHARE_UNIT = 1e6;
    uint256 constant RELEASE_DELAY = 14 days;

    uint256 stakers;
    mapping(uint256 loanId => uint256) outstanding;

    function setUp() public override {
        super.setUp();
        vm.roll(100);
    }

    function test_setUp() public view {
        assertEq(pocket.authority(), address(authority));
        assertEq(pocket.stakedPlUsd(), address(sPlUsd));
        assertEq(pocket.plUsd(), address(plUsd));
        assertEq(pocket.loanRegistry(), address(loanRegistry));
    }

    function test_setLoanRegistry() public {
        address newLoanRegistry = makeAddr("newLoanRegistry");

        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.LoanRegistrySet(newLoanRegistry);

        vm.prank(admin);
        pocket.setLoanRegistry(newLoanRegistry);
        assertEq(pocket.loanRegistry(), newLoanRegistry);

        vm.prank(admin);
        vm.expectRevert(PocketUpgradeable.PocketSameValue.selector);
        pocket.setLoanRegistry(newLoanRegistry);

        vm.prank(admin);
        vm.expectRevert(PocketUpgradeable.PocketZeroAddress.selector);
        pocket.setLoanRegistry(address(0));
    }

    function test_defaultOpensPocket() public {
        _stake(600);
        _stake(400);

        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.PocketOpened(LOAN, 500, 200, 1_000 * SHARE_UNIT);

        assertEq(_default(500), 500);

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(LOAN);
        assertEq(pocketData.snapshotBlock, 200);
        assertEq(pocketData.supplyAtSnapshot, 1_000 * SHARE_UNIT);
        assertEq(pocketData.held, 500);
        assertEq(sPlUsd.totalAssets(), 500);
        _assertBacked();
    }

    function test_recoveriesClaimedBySnapshotHolders() public {
        address a = _stake(600);
        address b = _stake(400);
        _default(500);

        vm.roll(201);
        address c = makeAddr("c");
        vm.prank(b);
        sPlUsd.transfer(c, 400);
        address late = _stake(1_000);

        assertEq(_recover(200, 50), 200);
        _assertBacked();

        _unlock();
        assertEq(pocket.claimable(LOAN, a), 150);

        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Claimed(LOAN, a, 150);

        assertEq(_claim(a), 150);
        assertEq(_claim(b), 100);
        assertEq(_claim(c), 0);
        assertEq(_claim(late), 0);
        assertEq(plUsd.balanceOf(a), 150);
        assertEq(plUsd.balanceOf(b), 100);

        _recover(100, 0);
        _unlock();

        assertEq(_claim(a), 60);
        assertEq(_claim(a), 0);
        assertEq(pocket.claimed(LOAN, a), 210);
        assertEq(pocket.pocket(LOAN).held, 200);
        assertEq(pocket.pocket(LOAN).claimedTotal, 310);
        _assertBacked();
    }

    function test_aRecoveryFillsTheLoansUncoveredPartFirst() public {
        _stake(300);
        assertEq(_default(500), 300);

        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Released(LOAN, 450, 250, 250, 0, 10);

        assertEq(_recover(450, 10), 250);

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(LOAN);
        assertEq(pocketData.held, 50);
        assertEq(pocketData.reserved, 0);
        assertEq(pocketData.releasedTotal, 260);
        assertEq(pocketData.releasedPrincipal, 250);
        _assertBacked();

        assertEq(_recover(50, 0), 50);
        pocketData = pocket.pocket(LOAN);
        assertEq(pocketData.held, 0);
        assertEq(pocketData.releasedTotal, 310);
        _assertBacked();
    }

    function test_aRecoveryAndAWriteDownSplitTheSameWayInEitherOrder() public {
        uint256 snapshot = vm.snapshotState();
        _assertRecoveryAndWriteDownSplit(true);
        vm.revertToState(snapshot);
        _assertRecoveryAndWriteDownSplit(false);
    }

    function test_burnFromHeldOnly() public {
        _stake(1_000);
        _default(500);
        _recover(200, 0);

        uint256 balanceBefore = plUsd.balanceOf(address(pocket));
        uint256 totalSupplyBefore = plUsd.totalSupply();

        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Burned(LOAN, 400, 300, 0);

        vm.prank(address(loanRegistry));
        (uint256 burned, uint256 covered) = pocket.burn(LOAN, 400);
        assertEq(burned, 300);
        assertEq(covered, 0);

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(LOAN);
        assertEq(pocketData.held, 0);
        assertEq(pocketData.burnedTotal, 300);
        assertEq(pocketData.releasedTotal, 200);
        assertEq(plUsd.balanceOf(address(pocket)), balanceBefore - 300);
        assertEq(plUsd.totalSupply(), totalSupplyBefore - 300);
        _assertBacked();
    }

    function test_unrelease() public {
        _stake(1_000);
        _default(500);
        uint256 freed = _recover(200, 50);
        uint256 totalSupplyBefore = plUsd.totalSupply();

        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Unreleased(LOAN, freed, 200, 0, 0, 50);

        _reverse(LOAN, 200, 50);

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(LOAN);
        assertEq(pocketData.held, 500);
        assertEq(pocketData.releasedTotal, 0);
        assertEq(pocketData.releasedPrincipal, 0);
        assertEq(plUsd.balanceOf(address(pocket)), 500);
        assertEq(plUsd.totalSupply(), totalSupplyBefore - 50);
        _assertBacked();
    }

    function test_unreleaseRefusedOnceUnlocked() public {
        _stake(1_000);
        _default(500);
        _recover(200, 50);

        bytes memory exceedsReversible =
            abi.encodeWithSelector(PocketUpgradeable.PocketExceedsReversible.selector, LOAN);
        vm.startPrank(address(minter));
        vm.expectRevert(exceedsReversible);
        pocket.unrelease(LOAN, 201, 0);

        vm.expectRevert(exceedsReversible);
        pocket.unrelease(LOAN, 0, 51);

        _unlock();
        vm.expectRevert(exceedsReversible);
        pocket.unrelease(LOAN, 200, 0);

        vm.expectRevert(exceedsReversible);
        pocket.unrelease(LOAN, 0, 50);
        vm.stopPrank();
    }

    function test_anInterestOnlyRecoveryIsReversibleOnceClaimed() public {
        address a = _stake(1_000);
        _default(500);
        _recover(200, 0);
        _unlock();
        assertEq(_claim(a), 200);
        _recover(0, 0);

        _reverse(LOAN, 0, 0);
        assertEq(pocket.pocket(LOAN).held, 300);
        assertEq(pocket.pocket(LOAN).releasedTotal, 200);
        _assertBacked();
    }

    function test_unreleaseRefusedAfterPartialClaim() public {
        address a = _stake(500);
        address b = _stake(500);
        _default(500);
        _recover(50, 0);
        _recover(50, 0);
        _unlock();
        assertEq(_claim(a), 50);

        vm.prank(address(minter));
        vm.expectRevert(abi.encodeWithSelector(PocketUpgradeable.PocketExceedsReversible.selector, LOAN));
        pocket.unrelease(LOAN, 50, 0);

        assertEq(_claim(b), 50);

        (uint256 burned, uint256 covered) = _writeDown(LOAN, 400);
        assertEq(burned, 400);
        assertEq(covered, 0);
        _assertBacked();
    }

    function test_aRedefaultWithNothingUncoveredCarvesNothing() public {
        _stake(1_000);
        _default(500);
        assertEq(pocket.uncovered(LOAN), 0);

        assertEq(_redefaultAt(LOAN, 300), 0);
        assertEq(pocket.reversalPockets(LOAN).length, 0);
        assertEq(pocket.pocket(LOAN).snapshotBlock, 200);
        assertEq(pocket.pocket(LOAN).held, 500);
        assertEq(sPlUsd.totalAssets(), 500);
    }

    function test_notOpened() public {
        address lp = _stake(1_000);
        bytes memory notOpened = abi.encodeWithSelector(PocketUpgradeable.PocketNotOpened.selector, LOAN);

        vm.prank(address(minter));
        vm.expectRevert(notOpened);
        pocket.release(LOAN, 1, 0);

        vm.prank(address(minter));
        vm.expectRevert(notOpened);
        pocket.unrelease(LOAN, 0, 0);

        vm.prank(address(loanRegistry));
        vm.expectRevert(notOpened);
        pocket.burn(LOAN, 1);

        vm.prank(lp);
        vm.expectRevert(notOpened);
        pocket.claim(LOAN, address(0));

        vm.expectRevert(notOpened);
        pocket.settle(LOAN);

        vm.expectRevert(notOpened);
        pocket.claimable(LOAN, lp);

        vm.expectRevert(notOpened);
        pocket.releasable(LOAN);

        vm.expectRevert(notOpened);
        pocket.exposure(LOAN);

        vm.expectRevert(notOpened);
        pocket.pocket(LOAN);
    }

    function test_claimPausedAndWhitelisted() public {
        address a = _stake(1_000);
        _default(500);
        _recover(100, 0);

        vm.prank(pauser);
        pocket.pause();

        vm.prank(a);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        pocket.claim(LOAN, address(0));

        _recover(100, 0);

        vm.prank(pauser);
        pocket.unpause();

        _unlock();

        vm.prank(whitelistAdmin);
        whitelistRegistry.disallow(a);

        vm.prank(a);
        vm.expectRevert(abi.encodeWithSelector(WhitelistAccessedUpgradeable.WhitelistAccessedNoAccess.selector, a));
        pocket.claim(LOAN, address(0));

        vm.prank(whitelistAdmin);
        whitelistRegistry.allow(a);

        assertEq(_claim(a), 200);
    }

    function test_anyoneClaimsTheRecoveriesOfAHolderThatCannotCall() public {
        address a = _stake(500);
        address b = _stake(500);
        address pool = makeAddr("pool");

        uint256 shares = sPlUsd.balanceOf(b);
        vm.prank(b);
        sPlUsd.transfer(pool, shares);

        _default(500);
        _recover(500, 0);
        _unlock();

        assertEq(_claim(a), 250);
        assertEq(pocket.claimable(LOAN, pool), 250);

        vm.expectRevert(abi.encodeWithSelector(WhitelistAccessedUpgradeable.WhitelistAccessedNoAccess.selector, pool));
        pocket.claim(LOAN, pool);

        vm.prank(whitelistAdmin);
        whitelistRegistry.allow(pool);

        vm.prank(pauser);
        pocket.pause();

        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        pocket.claim(LOAN, pool);

        vm.prank(pauser);
        pocket.unpause();

        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Claimed(LOAN, pool, 250);

        vm.prank(a);
        assertEq(pocket.claim(LOAN, pool), 250);
        assertEq(pocket.claim(LOAN, pool), 0);
        assertEq(pocket.claimed(LOAN, pool), 250);
        assertEq(plUsd.balanceOf(pool), 250);
        assertEq(plUsd.balanceOf(a), 250);
        _assertBacked();
    }

    function test_aPocketOpenedWithNoSharesHasNoHolders() public {
        address lp = _stake(1_000);
        _redeemAll(lp);
        assertEq(_default(1_000), 0);

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(LOAN);
        assertEq(pocketData.supplyAtSnapshot, 0);
        assertEq(pocketData.held, 0);
        assertFalse(pocket.hasHolders(LOAN));

        bytes memory noHolders = abi.encodeWithSelector(PocketUpgradeable.PocketNoHolders.selector, LOAN);
        vm.prank(address(minter));
        vm.expectRevert(noHolders);
        pocket.release(LOAN, 1_000, 100);
        vm.prank(address(minter));
        vm.expectRevert(noHolders);
        pocket.release(LOAN, 1_000, 0);

        (uint256 burned, uint256 covered) = _writeDown(LOAN, 1_000);
        assertEq(burned, 0);
        assertEq(covered, 0);
        _assertBacked();
    }

    function test_aPocketWithNoSharesCannotBeGivenPlUsd() public {
        vm.prank(address(sPlUsd));
        vm.expectRevert(abi.encodeWithSelector(PocketUpgradeable.PocketNoHolders.selector, LOAN));
        pocket.open(LOAN, 1, 200, 0);

        vm.prank(address(sPlUsd));
        pocket.open(LOAN, 0, 200, 0);
        assertFalse(pocket.hasHolders(LOAN));
    }

    function test_aRedefaultReplacesAPocketWithNoHolders() public {
        address lp = _stake(1_000);
        _redeemAll(lp);
        assertEq(_defaultAt(LOAN, 1_000, 200), 0);

        vm.roll(201);
        address b = _stake(1_000);
        assertEq(_defaultAt(LOAN, 1_000, 300), 1_000);

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(LOAN);
        assertEq(pocketData.snapshotBlock, 300);
        assertEq(pocketData.supplyAtSnapshot, 1_000 * SHARE_UNIT);
        assertEq(pocketData.held, 1_000);
        assertTrue(pocket.hasHolders(LOAN));
        assertEq(pocket.holding()[0], LOAN);
        assertEq(pocket.carvedOut().length, 1);

        assertEq(_recover(1_000, 10), 1_000);
        _unlock();
        assertEq(_claim(b), 1_010);
        _assertBacked();
    }

    function test_anEmptyCarveOutFromAVaultWithSharesHasNoHolders() public {
        _stake(500);
        _defaultAt(LOAN + 1, 500, 150);
        assertEq(sPlUsd.totalAssets(), 0);
        assertEq(_default(1_000), 0);
        assertFalse(pocket.hasHolders(LOAN));
        assertEq(pocket.pocket(LOAN).supplyAtSnapshot, 0);

        assertEq(_defaultAt(LOAN + 2, 0, 200), 0);
        assertTrue(pocket.hasHolders(LOAN + 2));

        vm.roll(250);
        deal(address(plUsd), address(sPlUsd), 10, true);
        _stake(990);
        assertEq(_defaultAt(LOAN, 1_000, 300), 1_000);

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(LOAN);
        assertEq(pocketData.snapshotBlock, 300);
        assertEq(pocketData.supplyAtSnapshot, sPlUsd.totalSupply());
        assertEq(pocketData.held, 1_000);
        assertTrue(pocket.hasHolders(LOAN));
    }

    function test_aRedefaultCarvesWhatTheFirstCarveOutCouldNotCover() public {
        address a = _stake(300);
        assertEq(_default(500), 300);
        assertEq(pocket.uncovered(LOAN), 200);

        vm.roll(250);
        deal(address(plUsd), address(sPlUsd), 10, true);
        address b = _stake(990);

        vm.roll(300);
        uint256 topUp = _reversalPocketId(LOAN, 1);
        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.TopUpPocketOpened(LOAN, topUp);
        vm.prank(address(loanRegistry));
        assertEq(sPlUsd.carveOut(LOAN, 200), 200);

        assertEq(pocket.uncovered(LOAN), 0);
        _assertReversalPocket(LOAN, 0, 200);
        PocketUpgradeable.PocketData memory topUpData = pocket.pocket(topUp);
        assertEq(topUpData.snapshotBlock, 300);
        assertEq(topUpData.supplyAtSnapshot, sPlUsd.totalSupply());
        assertEq(topUpData.held, 200);
        assertEq(pocket.pocket(LOAN).held, 300);
        assertEq(sPlUsd.totalAssets(), 800);

        assertEq(_recover(200, 0), 200);
        _unlock();
        uint256 supply = topUpData.supplyAtSnapshot;
        assertEq(_claim(a), 0);
        assertEq(_claim(a, topUp), 200 * sPlUsd.balanceOf(a) / supply);
        assertEq(_claim(b, topUp), 200 * sPlUsd.balanceOf(b) / supply);
    }

    function test_aWriteDownTakesTheTopUpBeforeLeavingAGap() public {
        _stake(300);
        _default(500);
        vm.roll(250);
        deal(address(plUsd), address(sPlUsd), 10, true);
        _stake(90);
        assertEq(_redefaultAt(LOAN, 300), 100);
        assertEq(pocket.uncovered(LOAN), 100);
        _assertReversalPocket(LOAN, 0, 100);

        (uint256 burned, uint256 covered) = _writeDown(LOAN, 400);
        assertEq(burned, 400);
        assertEq(covered, 0);
        assertEq(pocket.pocket(LOAN).held, 0);
        assertEq(pocket.pocket(_reversalPocketId(LOAN, 1)).held, 0);
        _assertReversalPocket(LOAN, 0, 0);
        assertEq(pocket.uncovered(LOAN), 100);
        assertEq(plUsd.balanceOf(address(pocket)), 0);
    }

    function test_aRedefaultTakesOverTheGapsOfEveryPocket() public {
        _stake(1_000);
        _default(500);
        uint256 reversal = _openReversalAt(LOAN, 300, 210);
        vm.roll(220);
        assertEq(_cover(400), 400);
        assertEq(pocket.pocket(LOAN).held, 250);
        assertEq(pocket.pocket(reversal).held, 150);
        assertEq(pocket.uncovered(LOAN), 400);

        vm.roll(250);
        _stake(1_000);
        assertEq(_redefaultAt(LOAN, 300), 400);
        assertEq(pocket.uncovered(LOAN), 0);
        _assertReversalPocket(LOAN, 0, 150);
        _assertReversalPocket(LOAN, 1, 400);

        (uint256 burned, uint256 covered) = _writeDown(LOAN, 800);
        assertEq(burned, 800);
        assertEq(covered, 0);
        assertEq(plUsd.balanceOf(address(pocket)), 0);
    }

    function test_aPocketWithSharesHasHolders() public {
        _stake(1_000);
        _default(500);
        assertTrue(pocket.hasHolders(LOAN));

        vm.expectRevert(abi.encodeWithSelector(PocketUpgradeable.PocketNotOpened.selector, LOAN + 1));
        pocket.hasHolders(LOAN + 1);
    }

    function test_anyoneCanSettle() public {
        _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 201);
        vm.roll(300);
        _recoverLoan(3, 500, 0);
        _recoverLoan(4, 500, 0);

        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Settled(3, 400, 0);

        vm.prank(makeAddr("anyone"));
        assertEq(pocket.settle(3), 400);
    }

    function test_aLossTheVaultCannotTakeIsBurnedFromThePockets() public {
        _stake(1_000);
        assertEq(_default(1_000), 1_000);
        assertEq(sPlUsd.totalAssets(), 0);

        assertEq(_cover(200), 200);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(LOAN);
        assertEq(pocketData.held, 800);
        assertEq(pocketData.burnedTotal, 200);
        _assertBacked();

        assertEq(_recover(1_000, 0), 800);
        _assertBacked();
    }

    function test_coverIsProRataAndBurnsExactlyWhatItReports() public {
        _stake(400);
        _defaultAt(3, 300, 200);
        _defaultAt(4, 100, 201);

        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Covered(3, false, 0, 75);
        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Covered(4, false, 0, 26);
        assertEq(_cover(101), 101);
        assertEq(pocket.pocket(3).held, 225);
        assertEq(pocket.pocket(4).held, 74);
        _assertAllBacked(3, 4);

        assertEq(_cover(1_000), 299);
        assertEq(pocket.pocket(3).held, 0);
        assertEq(pocket.pocket(4).held, 0);
        assertEq(pocket.holding().length, 0);
        assertEq(_cover(1), 0);
        _assertAllBacked(3, 4);
    }

    function test_aWriteDownBeyondItsPocketIsBurnedFromOlderPockets() public {
        _stake(600);
        assertEq(_defaultAt(3, 500, 200), 500);
        assertEq(_defaultAt(4, 500, 201), 100);

        vm.roll(300);
        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Covered(3, true, 4, 400);
        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Burned(4, 500, 100, 400);
        (uint256 burned, uint256 covered) = _writeDown(4, 500);
        assertEq(burned, 100);
        assertEq(covered, 400);
        assertEq(pocket.pocket(4).held, 0);
        assertEq(pocket.pocket(3).held, 100);
        assertEq(pocket.pocket(3).burnedTotal, 400);
        _assertAllBacked(3, 4);

        assertEq(_recoverLoan(3, 500, 0), 100);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(3);
        assertEq(pocketData.held, 0);
        assertEq(pocketData.reserved, 0);
        assertEq(pocketData.releasedTotal, 100);
        _assertAllBacked(3, 4);
    }

    function test_aWriteDownIsNotBurnedFromYoungerPockets() public {
        _stake(100);
        assertEq(_defaultAt(3, 500, 200), 100);
        vm.roll(201);
        deal(address(plUsd), address(sPlUsd), 1, true);
        _stake(1_000);
        assertEq(_defaultAt(4, 500, 202), 500);

        vm.roll(300);
        (uint256 burned, uint256 covered) = _writeDown(3, 500);
        assertEq(burned, 100);
        assertEq(covered, 0);
        assertEq(pocket.pocket(4).held, 500);
        _assertAllBacked(3, 4);
    }

    function test_repaidPrincipalIsKeptBackForWhatAYoungerDefaultLacks() public {
        address a = _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 201);
        assertEq(pocket.exposure(3), 0);
        assertEq(pocket.exposure(4), 0);

        vm.roll(300);
        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Released(3, 500, 500, 100, 400, 7);
        assertEq(_recoverLoan(3, 500, 7), 500);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(3);
        assertEq(pocketData.held, 0);
        assertEq(pocketData.reserved, 400);
        assertEq(pocketData.releasedTotal, 107);
        assertEq(pocketData.releasedPrincipal, 100);
        _unlock();
        assertEq(pocket.claimable(3, a), 107);
        uint256[] memory holding = pocket.holding();
        assertEq(holding.length, 2);
        assertEq(holding[0], 3);
        assertEq(holding[1], 4);
        _assertAllBacked(3, 4);

        (uint256 burned, uint256 covered) = _writeDown(4, 500);
        assertEq(burned, 100);
        assertEq(covered, 400);
        pocketData = pocket.pocket(3);
        assertEq(pocketData.reserved, 0);
        assertEq(pocketData.burnedTotal, 400);
        assertEq(pocketData.releasedTotal, 107);
        assertEq(_claim(a, 3), 107);
        assertEq(pocket.holding().length, 0);
        _assertAllBacked(3, 4);
    }

    function test_caseTwoEndsTheSameInEitherOrder() public {
        uint256 snapshot = vm.snapshotState();
        (uint256 claimable, uint256 keptBack, uint256 burnedTotal, uint256 balance) = _caseTwoEnd(true);
        vm.revertToState(snapshot);
        (uint256 claimable2, uint256 keptBack2, uint256 burnedTotal2, uint256 balance2) = _caseTwoEnd(false);

        assertEq(claimable, claimable2);
        assertEq(keptBack, keptBack2);
        assertEq(burnedTotal, burnedTotal2);
        assertEq(balance, balance2);
        assertEq(claimable, 100);
        assertEq(keptBack, 0);
        assertEq(burnedTotal, 500);
        assertEq(balance, 100);
    }

    function test_keptBackPrincipalIsReleasedOnceTheYoungerLoanIsRecovered() public {
        address a = _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 201);
        vm.roll(300);
        _recoverLoan(3, 500, 0);
        assertEq(pocket.pocket(3).reserved, 400);

        assertEq(_recoverLoan(4, 500, 0), 100);
        assertEq(pocket.exposure(3), 0);
        assertEq(pocket.releasable(3), 400);
        _unlock();
        assertEq(pocket.claimable(3, a), 100);
        assertEq(pocket.pocket(3).reserved, 400);

        assertEq(pocket.settle(3), 400);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(3);
        assertEq(pocketData.reserved, 0);
        assertEq(pocketData.releasedTotal, 500);
        assertEq(pocket.settle(3), 0);
        assertEq(_claim(a, 3), 500);
        assertEq(_claim(a, 4), 100);
        _assertAllBacked(3, 4);
    }

    function test_claimPaysOnlyWhatIsReleased() public {
        address a = _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 201);
        vm.roll(300);
        _recoverLoan(3, 500, 0);
        assertEq(_recoverLoan(4, 150, 0), 0);
        assertEq(pocket.exposure(3), 250);

        _unlock();
        assertEq(_claim(a, 3), 100);
        assertEq(pocket.releasable(3), 150);
        assertEq(pocket.settle(3), 150);
        assertEq(_claim(a, 3), 150);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(3);
        assertEq(pocketData.reserved, 250);
        assertEq(pocketData.releasedTotal, 250);
        _assertAllBacked(3, 4);
    }

    function test_aChargeForAnotherLoanIsRefilledBeforeTheStakersArePaid() public {
        address a = _stake(1_000);
        _defaultAt(3, 600, 200);
        assertEq(_defaultAt(4, 600, 201), 400);

        vm.roll(300);
        (uint256 burned, uint256 covered) = _writeDown(4, 600);
        assertEq(burned, 400);
        assertEq(covered, 200);
        assertEq(pocket.pocket(3).held, 400);
        assertEq(_recoverLoan(3, 300, 0), 100);
        (burned, covered) = _writeDown(3, 300);
        assertEq(burned, 300);
        assertEq(covered, 0);
        _unlock();
        assertEq(_claim(a, 3), 100);
        _assertAllBacked(3, 4);
    }

    function test_aLossOfTheVaultIsSharedByHeldAndKeptBackPlUsd() public {
        _stake(1_000);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 1_000, 201);
        vm.roll(300);
        _recoverLoan(3, 500, 0);
        assertEq(pocket.pocket(3).held, 0);
        assertEq(pocket.pocket(3).reserved, 500);

        assertEq(_cover(300), 300);
        PocketUpgradeable.PocketData memory pocket3 = pocket.pocket(3);
        PocketUpgradeable.PocketData memory pocket4 = pocket.pocket(4);
        assertEq(pocket3.reserved, 350);
        assertEq(pocket3.burnedTotal, 150);
        assertEq(pocket4.held, 350);
        assertEq(pocket4.burnedTotal, 150);
        _assertAllBacked(3, 4);
    }

    function test_unreleaseRestoresOnlyWhatWasNotBurnedMeanwhile() public {
        _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 201);
        vm.roll(300);
        _recoverLoan(3, 500, 10);
        _writeDown(4, 500);

        _reverse(3, 500, 10);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(3);
        assertEq(pocketData.held, 100);
        assertEq(pocketData.reserved, 0);
        assertEq(pocketData.releasedTotal, 0);
        assertEq(pocketData.releasedPrincipal, 0);
        assertEq(pocketData.burnedTotal, 400);
        _assertAllBacked(3, 4);
    }

    function test_aReversalSplitsTheRepaidPrincipalLeftByTodaysExposure() public {
        address a = _stake(600);
        _defaultAt(3, 500, 200);
        assertEq(_recoverLoan(3, 100, 0), 100);
        assertEq(pocket.pocket(3).releasedPrincipal, 100);
        assertEq(_defaultAt(4, 500, 201), 100);
        assertEq(_recoverLoan(3, 100, 0), 100);
        assertEq(pocket.pocket(3).reserved, 100);

        _reverse(3, 100, 0);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(3);
        assertEq(pocketData.held, 400);
        assertEq(pocketData.reserved, 100);
        assertEq(pocketData.releasedPrincipal, 0);
        assertEq(pocket.claimable(3, a), 0);
        _assertAllBacked(3, 4);
    }

    function test_aReversalReleasesWhatNoYoungerDefaultNeeds() public {
        address a = _stake(1_000);
        _defaultAt(3, 500, 200);
        _recoverLoan(3, 100, 0);
        _recoverLoan(3, 100, 0);

        vm.recordLogs();
        _reverse(3, 100, 0);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(pocket));
        assertEq(logs[0].topics[0], PocketUpgradeable.Unreleased.selector);
        assertEq(logs[0].topics[1], bytes32(uint256(3)));
        assertEq(logs[0].data, abi.encode(100, 100, 100, 0, 0));

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(3);
        assertEq(pocketData.held, 400);
        assertEq(pocketData.reserved, 0);
        assertEq(pocketData.releasedPrincipal, 100);
        _unlock();
        assertEq(pocket.claimable(3, a), 100);
        _assertBacked();
    }

    function test_defaultsInTheSameBlockKeepBackForEachOther() public {
        _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 200);
        assertEq(pocket.exposure(3), 0);
        assertEq(pocket.exposure(4), 0);

        assertEq(_recoverLoan(4, 400, 0), 0);
        assertEq(_recoverLoan(3, 500, 0), 500);
        assertEq(pocket.pocket(3).reserved, 0);
    }

    function test_aLossOfTheVaultKeepsBackForADefaultInTheSameBlock() public {
        _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 200);
        vm.roll(300);
        _recoverLoan(3, 500, 0);

        assertEq(_cover(50), 50);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(3);
        assertEq(pocketData.reserved, 360);
        assertEq(pocketData.releasedTotal, 100);

        (uint256 burned, uint256 covered) = _writeDown(4, 500);
        assertEq(burned, 90);
        assertEq(covered, 360);
        _assertAllBacked(3, 4);
    }

    function test_aLossTakesKeptBackPrincipalBeforeWhatBacksTheLoansOutstanding() public {
        _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 201);
        vm.roll(300);
        assertEq(_recoverLoan(3, 300, 0), 300);
        assertEq(pocket.pocket(3).held, 200);
        assertEq(pocket.pocket(3).reserved, 300);

        assertEq(_cover(50), 50);
        assertEq(pocket.pocket(3).held, 200);
        assertEq(pocket.pocket(3).reserved, 259);

        _recoverLoan(4, 500, 0);
        assertEq(pocket.settle(3), 259);
        (uint256 burned, uint256 covered) = _writeDown(3, 200);
        assertEq(burned, 200);
        assertEq(covered, 0);
        _assertAllBacked(3, 4);
    }

    function test_theCarvedOutListFollowsEachPocketsHeld() public {
        _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 201);
        _assertCarvedOut(0, 3, 200, 500);
        _assertCarvedOut(1, 4, 201, 100);

        vm.roll(300);
        _cover(50);
        _assertCarvedOut(0, 3, 200, 459);
        _assertCarvedOut(1, 4, 201, 91);

        _writeDown(4, 500);
        _assertCarvedOut(0, 3, 200, 50);
        _assertCarvedOut(1, 4, 201, 0);
    }

    function test_settleStopsTrackingClosedLoans() public {
        _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 201);
        _defaultAt(5, 100, 202);

        vm.roll(300);
        _writeDown(4, 500);
        _close(4);
        _recoverLoan(3, 500, 0);
        _assertCarvedOutIds(3, 4, 5);

        pocket.settle(5);
        _assertCarvedOutIds(3, 4, 5);

        pocket.settle(3);
        PocketUpgradeable.CarvedOutLoan[] memory loans = pocket.carvedOut();
        assertEq(loans.length, 2);
        assertEq(loans[0].loanId, 3);
        assertEq(loans[1].loanId, 5);

        _close(3);
        pocket.settle(3);
        loans = pocket.carvedOut();
        assertEq(loans.length, 1);
        assertEq(loans[0].loanId, 5);
    }

    function test_aLossOfTheVaultDoesNotDependOnWhoSettledBefore() public {
        uint256 snapshot = vm.snapshotState();
        uint256[4] memory settled = _vaultLossAfterTheYoungerGapIsFilled(true);
        vm.revertToState(snapshot);
        uint256[4] memory unsettled = _vaultLossAfterTheYoungerGapIsFilled(false);

        for (uint256 i; i < 4; ++i) {
            assertEq(unsettled[i], settled[i]);
        }
        assertEq(settled[0], 20);
        assertEq(settled[1], 30);
        assertEq(settled[2], 0);
        assertEq(settled[3], 100);
    }

    function test_aWriteDownDoesNotChargePrincipalNoLongerNeeded() public {
        uint256 snapshot = vm.snapshotState();
        (uint256 burned, uint256 covered, uint256 loan3Paid) = _writeDownWithPrincipalNoLongerNeeded(false);
        assertEq(burned, 400);
        assertEq(covered, 100);
        assertEq(loan3Paid, 25);

        vm.revertToState(snapshot);
        (burned, covered, loan3Paid) = _writeDownWithPrincipalNoLongerNeeded(true);
        assertEq(burned, 400);
        assertEq(covered, 100);
        assertEq(loan3Paid, 25);
    }

    function test_aNewDefaultDoesNotKeepBackPrincipalNoLongerNeeded() public {
        uint256 snapshot = vm.snapshotState();
        assertEq(_newDefaultWithPrincipalNoLongerNeeded(false), 500);

        vm.revertToState(snapshot);
        assertEq(_newDefaultWithPrincipalNoLongerNeeded(true), 500);
    }

    function test_aWriteDownKeepsBackWhatItsShortfallNeeds() public {
        _stake(1_000);
        _defaultAt(3, 300, 200);
        _defaultAt(4, 300, 201);
        assertEq(_defaultAt(5, 600, 202), 400);
        vm.roll(300);
        _recoverLoan(3, 300, 0);
        assertEq(pocket.pocket(3).reserved, 200);

        (uint256 burned, uint256 covered) = _writeDown(5, 600);
        assertEq(burned, 400);
        assertEq(covered, 200);
        assertEq(pocket.pocket(3).burnedTotal, 80);
        assertEq(pocket.pocket(4).burnedTotal, 120);
        _assertAllBacked(3, 4, 5);
    }

    function test_whichOlderPocketPaysCanDependOnTheOrder() public {
        uint256 snapshot = vm.snapshotState();
        (uint256 paid3, uint256 paid4) = _olderPocketsPaid(false);
        assertEq(paid3, 90);
        assertEq(paid4, 270);

        vm.revertToState(snapshot);
        (paid3, paid4) = _olderPocketsPaid(true);
        assertEq(paid3, 79);
        assertEq(paid4, 281);
    }

    function test_aYoungerGapIsKeptBackOnceAcrossTheOlderPockets() public {
        uint256 snapshot = vm.snapshotState();
        assertEq(_paidAfterAYoungerGap(2, false), 200);
        vm.revertToState(snapshot);
        assertEq(_paidAfterAYoungerGap(1, false), 200);
        vm.revertToState(snapshot);
        assertEq(_paidAfterAYoungerGap(2, true), 200);
        vm.revertToState(snapshot);
        assertEq(_paidAfterAYoungerGap(1, true), 200);
    }

    function test_eachGapIsSharedOnlyByThePocketsOlderThanIt() public {
        _stake(600);
        _defaultAt(3, 300, 200);
        assertEq(_defaultAt(4, 400, 201), 300);
        vm.roll(202);
        deal(address(plUsd), address(sPlUsd), 10, true);
        _stake(1_000);
        _defaultAt(5, 300, 203);
        assertEq(_defaultAt(6, 810, 204), 710);

        vm.roll(300);
        _recoverLoan(3, 300, 0);
        _recoverLoan(5, 300, 0);
        assertEq(pocket.pocket(3).reserved, 200);
        assertEq(pocket.pocket(5).reserved, 75);
        assertEq(pocket.exposure(3), 157);
        assertEq(pocket.exposure(5), 43);

        assertEq(pocket.settle(5), 32);
        assertEq(pocket.pocket(3).reserved, 157);
        assertEq(pocket.pocket(5).reserved, 43);
        assertEq(pocket.settle(3), 0);
        assertEq(pocket.settle(5), 0);
        assertEq(pocket.uncovered(4) + pocket.uncovered(6), 200);
    }

    function test_aYoungerRecoveryReversedAfterSettleIsNotKeptBackForAgain() public {
        _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 201);
        vm.roll(300);
        _recoverLoan(3, 500, 0);
        _recoverLoan(4, 500, 0);
        assertEq(pocket.settle(3), 400);

        _reverse(4, 500, 0);
        assertEq(pocket.exposure(3), 0);
        (uint256 burned, uint256 covered) = _writeDown(4, 500);
        assertEq(burned, 100);
        assertEq(covered, 0);
        _assertAllBacked(3, 4);
    }

    function test_holdingListsThePocketsWithPlUsd() public {
        _stake(1_000);
        _defaultAt(3, 500, 200);
        uint256[] memory holding = pocket.holding();
        assertEq(holding.length, 1);
        assertEq(holding[0], 3);

        vm.roll(300);
        _recoverLoan(3, 500, 0);
        assertEq(pocket.holding().length, 0);

        _reverse(3, 500, 0);
        assertEq(pocket.holding()[0], 3);

        _writeDown(3, 500);
        assertEq(pocket.holding().length, 0);

        _defaultAt(4, 500, 400);
        assertEq(_defaultAt(5, 500, 401), 0);
        vm.roll(500);
        _recoverLoan(4, 500, 0);
        holding = pocket.holding();
        assertEq(holding.length, 1);
        assertEq(holding[0], 4);

        _writeDown(5, 500);
        assertEq(pocket.holding().length, 0);
    }

    function test_largeAmounts() public {
        uint256 big = 1e30;
        address a = _stake(big);
        _default(big);
        _recover(big, 0);
        _unlock();

        assertEq(pocket.claimable(LOAN, a), big);
    }

    function test_aReversalOpensAPocketOfItsOwn() public {
        address a = _stake(1_000);
        _default(300);
        uint256 supply = sPlUsd.totalSupply();
        uint256 pocketId = _reversalPocketId(LOAN, 1);

        vm.roll(250);
        _setOutstanding(LOAN, 500);
        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.PocketOpened(pocketId, 200, 250, supply);
        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.ReversalPocketOpened(LOAN, pocketId);
        vm.prank(address(loanRegistry));
        assertEq(sPlUsd.carveOutReversal(LOAN, 200), 200);

        assertEq(pocket.pocket(LOAN).held, 300);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(pocketId);
        assertEq(pocketData.held, 200);
        assertEq(pocketData.snapshotBlock, 250);
        assertEq(pocketData.supplyAtSnapshot, supply);
        assertEq(sPlUsd.totalAssets(), 500);
        assertEq(pocket.exposure(LOAN), 0);
        assertEq(pocket.exposure(pocketId), 0);
        assertEq(pocket.claimable(pocketId, a), 0);
        _assertReversalPocket(LOAN, 0, 200);
        _assertCarvedOut(0, LOAN, 200, 300);
        _assertCarvedOut(1, pocketId, 250, 200);
        _assertAllBacked(LOAN, pocketId);
    }

    function test_aRecoveryPaysTheReversalPocketFirst() public {
        address a = _stake(500);
        _default(300);
        vm.roll(201);
        _redeemAll(a);
        address b = _stake(400);
        uint256 pocketId = _openReversalAt(LOAN, 200, 250);

        assertEq(_recover(150, 0), 150);
        _unlock();
        assertEq(pocket.claimable(LOAN, a), 0);
        assertEq(pocket.claimable(pocketId, b), 150);
        _assertReversalPocket(LOAN, 0, 50);

        assertEq(_recover(150, 0), 150);
        _unlock();
        assertEq(pocket.claimable(LOAN, a), 100);
        assertEq(pocket.claimable(pocketId, b), 200);
        assertEq(pocket.claimable(pocketId, a), 0);
        _assertReversalPocket(LOAN, 0, 0);

        assertEq(_recover(200, 0), 200);
        _unlock();
        assertEq(_claim(a), 300);
        assertEq(_claim(b, pocketId), 200);
        _assertAllBacked(LOAN, pocketId);
    }

    function test_aRecoveryAndAWriteDownSplitTheSameWayBetweenTheLoansPockets() public {
        uint256 snapshot = vm.snapshotState();
        _assertReversalSplit(true);
        vm.revertToState(snapshot);
        _assertReversalSplit(false);
    }

    function test_aReversedRecoveryGoesBackToThePocketItPaid() public {
        _stake(1_000);
        _default(300);
        _recover(100, 0);
        uint256 pocketId = _openReversalAt(LOAN, 200, 250);

        _recover(150, 0);
        _reverse(LOAN, 150, 0);
        assertEq(pocket.pocket(LOAN).releasedTotal, 100);
        assertEq(pocket.pocket(pocketId).held, 200);
        _assertReversalPocket(LOAN, 0, 200);

        _recover(200, 0);
        _recover(50, 0);
        _reverse(LOAN, 50, 0);
        assertEq(pocket.pocket(LOAN).held, 200);
        assertEq(pocket.pocket(LOAN).releasedTotal, 100);
        assertEq(pocket.pocket(pocketId).releasedTotal, 200);

        _reverse(LOAN, 250, 0);
        assertEq(pocket.pocket(LOAN).held, 250);
        assertEq(pocket.pocket(LOAN).releasedTotal, 50);
        assertEq(pocket.pocket(pocketId).held, 200);
        assertEq(pocket.pocket(pocketId).releasedTotal, 0);
        _assertReversalPocket(LOAN, 0, 200);
        _assertAllBacked(LOAN, pocketId);

        _setOutstanding(LOAN, 501);
        vm.prank(address(minter));
        vm.expectRevert(abi.encodeWithSelector(PocketUpgradeable.PocketExceedsReversible.selector, LOAN));
        pocket.unrelease(LOAN, 51, 0);
    }

    function test_aClaimFromTheDefaultPocketLeavesTheReversalPocketReversible() public {
        address a = _stake(1_000);
        _default(300);
        _recover(100, 0);
        _unlock();
        assertEq(_claim(a), 100);
        uint256 pocketId = _openReversalAt(LOAN, 200, 250);

        _recover(200, 0);
        _reverse(LOAN, 200, 0);
        assertEq(pocket.pocket(pocketId).held, 200);

        _recover(200, 0);
        _unlock();
        assertEq(_claim(a, pocketId), 200);
        _setOutstanding(LOAN, 400);
        vm.prank(address(minter));
        vm.expectRevert(abi.encodeWithSelector(PocketUpgradeable.PocketExceedsReversible.selector, LOAN));
        pocket.unrelease(LOAN, 200, 0);
    }

    function test_unreleaseRefillsTheGapALaterRecoveryWasReleasedAgainst() public {
        address a = _stake(300);
        assertEq(_default(500), 300);
        assertEq(_recover(150, 0), 0);
        assertEq(_recover(200, 0), 150);
        assertEq(pocket.pocket(LOAN).releasedTotal, 150);

        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Unreleased(LOAN, 150, 150, 0, 0, 0);
        _reverse(LOAN, 150, 0);

        assertEq(pocket.pocket(LOAN).held, 300);
        _unlock();
        assertEq(pocket.claimable(LOAN, a), 0);
        (uint256 burned,) = _writeDown(LOAN, 300);
        assertEq(burned, 300);
        _assertBacked();
    }

    function test_unreleaseRestoresOnlyWhatTheLoanStillNeeds() public {
        _stake(300);
        _default(500);
        _recover(150, 0);
        _recover(100, 0);

        _reverse(LOAN, 100, 0);
        assertEq(pocket.pocket(LOAN).held, 300);
        assertEq(pocket.pocket(LOAN).releasedTotal, 0);

        _reverse(LOAN, 150, 0);
        assertEq(pocket.pocket(LOAN).held, 300);
        assertEq(pocket.pocket(LOAN).releasedTotal, 0);
        _assertBacked();
    }

    function test_whatTheVaultCannotFundIsLeftToTheDefaultPocket() public {
        _stake(450);
        _defaultAt(3, 100, 200);
        _defaultAt(4, 300, 201);
        uint256 pocketId = _openReversalAt(4, 200, 250);
        _assertReversalPocket(4, 0, 50);
        assertEq(pocket.pocket(pocketId).held, 50);
        assertEq(pocket.pocket(4).held, 300);
        assertEq(pocket.exposure(3), 0);
        assertEq(pocket.exposure(4), 0);
        assertEq(pocket.exposure(pocketId), 0);

        assertEq(_recoverLoan(3, 100, 0), 100);
        assertEq(pocket.pocket(3).reserved, 100);

        (uint256 burned, uint256 covered) = _writeDown(4, 500);
        assertEq(burned, 350);
        assertEq(covered, 100);
        _assertAllBacked(3, 4, pocketId);
    }

    function test_whatTheVaultCannotFundIsTakenBackFromTheDefaultPocketsRelease() public {
        address a = _stake(300);
        _default(300);
        _recover(250, 0);
        assertEq(pocket.pocket(LOAN).releasedTotal, 250);

        vm.roll(250);
        _setOutstanding(LOAN, 250);
        vm.expectEmit(address(pocket));
        emit PocketUpgradeable.Unreleased(LOAN, 200, 200, 50, 0, 0);
        vm.prank(address(loanRegistry));
        assertEq(sPlUsd.carveOutReversal(LOAN, 200), 0);

        assertEq(pocket.reversalPockets(LOAN).length, 0);
        assertEq(pocket.pocket(LOAN).held, 250);
        _unlock();
        assertEq(pocket.claimable(LOAN, a), 50);
        (uint256 burned,) = _writeDown(LOAN, 250);
        assertEq(burned, 250);
        _assertBacked();
    }

    function test_whatTheVaultCannotFundIsTakenBackFromAnOlderReversalPocket() public {
        _stake(500);
        _default(300);
        uint256 pocketId = _openReversalAt(LOAN, 100, 250);
        _recover(80, 0);
        assertEq(pocket.pocket(pocketId).releasedTotal, 80);
        _assertReversalPocket(LOAN, 0, 20);

        uint256 newest = _openReversalAt(LOAN, 150, 260);
        assertEq(pocket.pocket(newest).held, 100);
        assertEq(pocket.pocket(pocketId).held, 70);
        assertEq(pocket.pocket(pocketId).releasedTotal, 30);
        _assertReversalPocket(LOAN, 0, 70);
        _assertReversalPocket(LOAN, 1, 100);

        (uint256 burned,) = _writeDown(LOAN, 470);
        assertEq(burned, 470);
        _assertAllBacked(LOAN, pocketId, newest);
    }

    function test_aRecoveryFillsEveryGapOfTheLoanFirst() public {
        _stake(500);
        _default(300);
        uint256 pocketId = _openReversalAt(LOAN, 200, 250);
        vm.roll(260);
        _cover(50);
        assertEq(pocket.pocket(LOAN).held, 270);
        assertEq(pocket.pocket(pocketId).held, 180);

        assertEq(_recover(60, 0), 10);
        assertEq(pocket.pocket(LOAN).held, 270);
        assertEq(pocket.pocket(pocketId).held, 170);
        _assertReversalPocket(LOAN, 0, 170);

        _reverse(LOAN, 60, 0);
        assertEq(pocket.pocket(LOAN).held, 270);
        assertEq(pocket.pocket(pocketId).held, 180);
        assertEq(pocket.pocket(pocketId).releasedTotal, 0);
        _assertAllBacked(LOAN, pocketId);
    }

    function test_aReversalTakesWhatItsPocketCannotRestoreFromTheLoansOthers() public {
        _stake(500);
        _default(200);
        uint256 pocketId = _openReversalAt(LOAN, 100, 250);
        _recover(200, 0);
        assertEq(pocket.pocket(pocketId).releasedTotal, 100);
        assertEq(pocket.pocket(LOAN).releasedTotal, 100);

        uint256 newest = _openReversalAt(LOAN, 300, 260);
        assertEq(pocket.pocket(newest).held, 200);
        assertEq(pocket.pocket(LOAN).held, 200);
        assertEq(pocket.pocket(LOAN).releasedTotal, 0);
        assertEq(pocket.pocket(pocketId).releasedTotal, 100);

        _reverse(LOAN, 100, 0);
        assertEq(pocket.pocket(pocketId).releasedTotal, 0);
        assertEq(pocket.pocket(pocketId).held, 100);
        _assertAllBacked(LOAN, pocketId, newest);
    }

    function test_whatTheVaultCannotFundTakesOnlyReservedPrincipalOnceClaimed() public {
        address a = _stake(450);
        _defaultAt(3, 300, 200);
        _defaultAt(4, 250, 201);
        _recoverLoan(3, 250, 0);
        assertEq(pocket.pocket(3).reserved, 100);
        _unlock();
        assertEq(_claim(a, 3), 150);

        vm.roll(250);
        _setOutstanding(3, 250);
        vm.prank(address(loanRegistry));
        sPlUsd.carveOutReversal(3, 200);

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(3);
        assertEq(pocketData.held, 150);
        assertEq(pocketData.reserved, 0);
        assertEq(pocketData.releasedTotal, 150);
        assertEq(pocket.claimable(3, a), 0);
        _assertAllBacked(3, 4);
    }

    function test_aReversalWithNoStakersLeftIsLeftToTheDefaultPocket() public {
        address a = _stake(500);
        _defaultAt(LOAN, 300, 200);
        vm.roll(201);
        _redeemAll(a);

        vm.roll(250);
        _setOutstanding(LOAN, 500);
        vm.prank(address(loanRegistry));
        assertEq(sPlUsd.carveOutReversal(LOAN, 200), 0);
        assertEq(pocket.reversalPockets(LOAN).length, 0);

        assertEq(_recover(200, 0), 0);
        assertEq(_recover(300, 0), 300);
        _unlock();
        assertEq(_claim(a), 300);
        _assertBacked();
    }

    function test_aDefaultAndItsReversalsInOneBlockAreRecovered() public {
        address a = _stake(1_000);
        _defaultAt(LOAN, 0, 200);
        uint256 first = _openReversalAt(LOAN, 100, 200);
        uint256 second = _openReversalAt(LOAN, 200, 200);

        assertEq(_recover(300, 0), 300);
        _unlock();
        assertEq(_claim(a), 0);
        assertEq(_claim(a, first), 100);
        assertEq(_claim(a, second), 200);

        _close(LOAN);
        pocket.settle(second);
        assertEq(pocket.carvedOut().length, 0);
    }

    function test_openReversalReverts() public {
        vm.prank(address(loanRegistry));
        vm.expectRevert(abi.encodeWithSelector(PocketUpgradeable.PocketNotOpened.selector, LOAN));
        sPlUsd.carveOutReversal(LOAN, 1);

        _default(500);
        vm.prank(address(loanRegistry));
        vm.expectRevert(abi.encodeWithSelector(PocketUpgradeable.PocketNoHolders.selector, LOAN));
        sPlUsd.carveOutReversal(LOAN, 1);
    }

    function test_aRecoveryIsLockedForFourteenDays() public {
        address a = _stake(1_000);
        _default(500);
        uint256 start = vm.getBlockTimestamp();
        _recover(200, 50);

        PocketUpgradeable.Recovery[] memory locked = pocket.lockedRecoveries(LOAN);
        assertEq(locked.length, 1);
        assertEq(locked[0].index, 0);
        assertEq(locked[0].unlocksAt, start + RELEASE_DELAY);
        assertEq(locked[0].principal, 200);
        assertEq(locked[0].released, 200);
        assertEq(locked[0].interest, 50);

        vm.warp(start + RELEASE_DELAY - 1);
        assertEq(pocket.pocket(LOAN).releasedTotal, 250);
        assertEq(pocket.claimable(LOAN, a), 0);
        assertEq(_claim(a), 0);

        vm.warp(start + RELEASE_DELAY);
        assertEq(pocket.lockedRecoveries(LOAN).length, 0);
        assertEq(_claim(a), 250);
        _assertBacked();
    }

    function test_eachRecoveryUnlocksOnItsOwn() public {
        address a = _stake(1_000);
        _default(500);
        _recover(100, 0);
        skip(7 days);
        _recover(50, 0);

        skip(7 days);
        assertEq(_claim(a), 100);
        skip(7 days);
        assertEq(_claim(a), 50);
        _assertBacked();
    }

    function test_aClaimDoesNotBlockReversingALaterRecovery() public {
        address a = _stake(1_000);
        _default(500);
        _recover(100, 0);
        _unlock();
        assertEq(_claim(a), 100);

        _recover(50, 0);
        skip(RELEASE_DELAY - 1);
        assertEq(_claim(a), 0);
        _reverse(LOAN, 50, 0);

        assertEq(pocket.pocket(LOAN).held, 400);
        assertEq(pocket.pocket(LOAN).releasedTotal, 100);
        (uint256 burned,) = _writeDown(LOAN, 400);
        assertEq(burned, 400);
        _unlock();
        assertEq(_claim(a), 0);
        assertEq(plUsd.balanceOf(address(pocket)), 0);
    }

    function test_reversingAGapFillingRecoveryLeavesUnlockedPrincipalAlone() public {
        address a = _stake(500);
        _default(500);
        _recover(100, 0);
        _unlock();
        _cover(50);

        assertEq(_recover(50, 0), 0);
        _reverse(LOAN, 50, 0);
        assertEq(pocket.pocket(LOAN).held, 350);
        assertEq(_claim(a), 100);
        _assertBacked();
    }

    function test_principalSettledOnceItsRecoveryUnlockedIsClaimableAtOnce() public {
        address a = _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 201);
        _recoverLoan(3, 500, 0);
        assertEq(pocket.lockedRecoveries(3)[0].released, 100);

        skip(7 days);
        _recoverLoan(4, 200, 0);
        assertEq(pocket.settle(3), 200);
        assertEq(pocket.lockedRecoveries(3)[0].released, 300);
        assertEq(pocket.claimable(3, a), 0);

        skip(7 days);
        assertEq(_claim(a, 3), 300);
        _recoverLoan(4, 200, 0);
        assertEq(pocket.settle(3), 200);
        assertEq(_claim(a, 3), 200);
        _assertAllBacked(3, 4);
    }

    function test_aReversalLocksWhatIsLeftUntilTheLatestRecoveryUnlocks() public {
        address a = _stake(1_000);
        _default(500);
        _recover(100, 0);
        skip(10 days);
        _recover(50, 0);
        _reverse(LOAN, 100, 0);
        assertEq(pocket.pocket(LOAN).releasedTotal, 50);

        skip(13 days);
        assertEq(_claim(a), 0);
        _reverse(LOAN, 50, 0);
        assertEq(pocket.pocket(LOAN).held, 500);
        assertEq(pocket.pocket(LOAN).releasedTotal, 0);
        _assertBacked();
    }

    function test_aReversalLocksWhatIsLeftInTheLoansOtherPocket() public {
        address a = _stake(1_000);
        _default(300);
        _recover(100, 0);
        uint256 pocketId = _openReversalAt(LOAN, 100, 250);
        skip(10 days);
        _recover(100, 0);

        _reverse(LOAN, 100, 0);
        assertEq(pocket.pocket(pocketId).held, 100);
        assertEq(pocket.pocket(LOAN).releasedTotal, 100);

        skip(13 days);
        assertEq(_claim(a), 0);
        _reverse(LOAN, 100, 0);
        assertEq(pocket.pocket(LOAN).held, 300);
        assertEq(pocket.pocket(pocketId).held, 100);
        _assertAllBacked(LOAN, pocketId);
    }

    function test_whatTheVaultCannotFundLocksWhatIsLeftUntilTheLatestRecoveryUnlocks() public {
        address a = _stake(300);
        _default(200);
        uint256 pocketId = _openReversalAt(LOAN, 100, 250);
        _recover(100, 0);
        skip(10 days);
        _recover(100, 0);

        vm.roll(260);
        _setOutstanding(LOAN, 200);
        vm.prank(address(loanRegistry));
        assertEq(sPlUsd.carveOutReversal(LOAN, 100), 0);
        assertEq(pocket.pocket(LOAN).held, 200);
        assertEq(pocket.pocket(pocketId).releasedTotal, 100);

        skip(13 days);
        assertEq(_claim(a, pocketId), 0);
        _reverse(LOAN, 100, 0);
        assertEq(pocket.pocket(pocketId).held, 100);
        assertEq(pocket.pocket(pocketId).releasedTotal, 0);
        _assertAllBacked(LOAN, pocketId);
    }

    function test_whatTheVaultCannotFundLeavesUnlockedPrincipalAlone() public {
        address a = _stake(300);
        _default(300);
        _recover(150, 0);
        _unlock();
        _recover(100, 0);

        vm.roll(250);
        _setOutstanding(LOAN, 250);
        vm.prank(address(loanRegistry));
        sPlUsd.carveOutReversal(LOAN, 200);

        assertEq(pocket.pocket(LOAN).held, 150);
        assertEq(_claim(a), 150);
        _assertBacked();
    }

    function testFuzz_claimsAreProRataAndBacked(uint256 stakeA, uint256 stakeB, uint256 principal, uint256 interest)
        public
    {
        stakeA = bound(stakeA, 1, 1e30);
        stakeB = bound(stakeB, 1, 1e30);

        address a = _stake(stakeA);
        address b = _stake(stakeB);
        uint256 moved = _default(stakeA + stakeB);

        principal = bound(principal, 0, moved);
        interest = bound(interest, 0, 1e30);
        _recover(principal, interest);

        uint256 releasedTotal = principal + interest;
        _unlock();
        uint256 paidA = _claim(a);
        uint256 paidB = _claim(b);

        assertEq(paidA, Math.mulDiv(releasedTotal, stakeA, stakeA + stakeB));
        assertEq(paidB, Math.mulDiv(releasedTotal, stakeB, stakeA + stakeB));
        assertLe(paidA + paidB, releasedTotal);
        _assertBacked();
    }

    function _assertReversalSplit(bool recoveryFirst) private {
        address a = _stake(1_000);
        _default(300);
        uint256 pocketId = _openReversalAt(LOAN, 200, 250);

        if (recoveryFirst) {
            _recover(250, 0);
            _writeDown(LOAN, 250);
        } else {
            _writeDown(LOAN, 250);
            _recover(250, 0);
        }

        assertEq(pocket.pocket(LOAN).burnedTotal, 250);
        assertEq(pocket.pocket(pocketId).burnedTotal, 0);
        _unlock();
        assertEq(pocket.claimable(LOAN, a), 50);
        assertEq(pocket.claimable(pocketId, a), 200);
        _assertAllBacked(LOAN, pocketId);
    }

    function _openReversalAt(uint256 loanId, uint256 principal, uint256 blockNumber)
        private
        returns (uint256 pocketId)
    {
        vm.roll(blockNumber);
        _setOutstanding(loanId, outstanding[loanId] + principal);
        vm.prank(address(loanRegistry));
        sPlUsd.carveOutReversal(loanId, principal);

        PocketUpgradeable.ReversalPocket[] memory reversals = pocket.reversalPockets(loanId);
        return reversals[reversals.length - 1].pocketId;
    }

    function _reversalPocketId(uint256 loanId, uint256 index) private pure returns (uint256) {
        return index << 128 | loanId;
    }

    function _assertReversalPocket(uint256 loanId, uint256 index, uint256 expectedOutstanding) private view {
        PocketUpgradeable.ReversalPocket memory reversal = pocket.reversalPockets(loanId)[index];
        assertEq(reversal.pocketId, _reversalPocketId(loanId, index + 1));
        assertEq(reversal.outstanding, expectedOutstanding);
    }

    function _assertRecoveryAndWriteDownSplit(bool recoveryFirst) private {
        _stake(300);
        _default(500);

        uint256 burned;
        if (recoveryFirst) {
            _recover(100, 0);
            (burned,) = _writeDown(LOAN, 400);
        } else {
            (burned,) = _writeDown(LOAN, 400);
            _recover(100, 0);
        }

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(LOAN);
        assertEq(burned, 300);
        assertEq(pocketData.releasedTotal, 0);
        assertEq(pocketData.held, 0);
        _assertBacked();
    }

    function _caseTwoEnd(bool recoveryFirst)
        private
        returns (uint256 claimable, uint256 keptBack, uint256 burnedTotal, uint256 balance)
    {
        address a = _stake(600);
        _defaultAt(3, 500, 200);
        _defaultAt(4, 500, 201);
        vm.roll(300);
        if (recoveryFirst) {
            _recoverLoan(3, 500, 0);
            _writeDown(4, 500);
        } else {
            _writeDown(4, 500);
            _recoverLoan(3, 500, 0);
        }
        pocket.settle(3);
        _assertAllBacked(3, 4);

        PocketUpgradeable.PocketData memory pocket3 = pocket.pocket(3);
        PocketUpgradeable.PocketData memory pocket4 = pocket.pocket(4);
        _unlock();
        claimable = pocket.claimable(3, a);
        keptBack = pocket3.held + pocket3.reserved;
        burnedTotal = pocket3.burnedTotal + pocket4.burnedTotal;
        balance = plUsd.balanceOf(address(pocket));
    }

    function _vaultLossAfterTheYoungerGapIsFilled(bool settleFirst) private returns (uint256[4] memory result) {
        address a = _stake(150);
        _defaultAt(3, 100, 200);
        assertEq(_defaultAt(4, 100, 201), 50);
        vm.roll(300);
        _recoverLoan(3, 100, 0);
        assertEq(pocket.pocket(3).reserved, 50);
        _recoverLoan(4, 50, 0);
        assertEq(pocket.releasable(3), 50);
        if (settleFirst) pocket.settle(3);

        result[0] = _cover(20);
        (result[1], result[2]) = _writeDown(4, 50);
        _assertAllBacked(3, 4);
        _unlock();
        result[3] = pocket.claimable(3, a);
    }

    function _writeDownWithPrincipalNoLongerNeeded(bool settleFirst)
        private
        returns (uint256 burned, uint256 covered, uint256 loan3Paid)
    {
        _stake(1_000);
        _defaultAt(3, 300, 200);
        _defaultAt(4, 300, 201);
        assertEq(_defaultAt(5, 600, 202), 400);
        vm.roll(300);
        _recoverLoan(3, 300, 0);
        assertEq(_recoverLoan(5, 100, 0), 0);
        assertEq(pocket.releasable(3), 100);
        if (settleFirst) pocket.settle(3);

        (burned, covered) = _writeDown(5, 500);
        _assertAllBacked(3, 4, 5);
        loan3Paid = pocket.pocket(3).burnedTotal;
    }

    function _newDefaultWithPrincipalNoLongerNeeded(bool settleFirst) private returns (uint256 loan3Released) {
        _stake(600);
        _defaultAt(3, 500, 200);
        assertEq(_defaultAt(4, 500, 201), 100);
        vm.roll(300);
        _recoverLoan(3, 500, 0);
        _recoverLoan(4, 500, 0);
        assertEq(pocket.releasable(3), 400);
        if (settleFirst) pocket.settle(3);

        assertEq(_defaultAt(5, 500, 400), 0);
        assertEq(pocket.releasable(3), 0);
        (uint256 burned, uint256 covered) = _writeDown(5, 500);
        assertEq(burned + covered, 0);
        _assertAllBacked(3, 4, 5);
        return pocket.pocket(3).releasedTotal;
    }

    function _olderPocketsPaid(bool recoveriesFirst) private returns (uint256 paid3, uint256 paid4) {
        _stake(420);
        _defaultAt(3, 100, 200);
        _defaultAt(4, 300, 201);
        assertEq(_defaultAt(5, 60, 202), 20);
        vm.roll(300);

        uint256 burned;
        uint256 covered;
        if (recoveriesFirst) {
            _recoverLoan(3, 100, 0);
            _recoverLoan(4, 300, 0);
            (burned, covered) = _writeDown(5, 60);
        } else {
            (burned, covered) = _writeDown(5, 60);
            _recoverLoan(3, 100, 0);
            _recoverLoan(4, 300, 0);
        }
        assertEq(burned, 20);
        assertEq(covered, 40);

        pocket.settle(3);
        pocket.settle(4);
        _assertAllBacked(3, 4, 5);
        return (pocket.pocket(3).releasedTotal, pocket.pocket(4).releasedTotal);
    }

    function _paidAfterAYoungerGap(uint256 olderLoans, bool loss) private returns (uint256 paid) {
        address a = _stake(600);
        for (uint256 i; i < olderLoans; ++i) {
            _defaultAt(3 + i, 600 / olderLoans, 200 + i);
        }
        assertEq(_defaultAt(5, 400, 202), 0);

        vm.roll(300);
        for (uint256 i; i < olderLoans; ++i) {
            _recoverLoan(3 + i, 600 / olderLoans, 0);
        }
        if (loss) assertEq(_cover(200), 200);
        (uint256 burned, uint256 covered) = _writeDown(5, 400);
        assertEq(burned, 0);
        assertEq(covered, loss ? 200 : 400);

        _unlock();
        uint256 owed = _owed(5);
        for (uint256 i; i < olderLoans; ++i) {
            pocket.settle(3 + i);
            paid += _claim(a, 3 + i);
            owed += _owed(3 + i);
        }
        assertEq(plUsd.balanceOf(address(pocket)), owed);
    }

    function _stake(uint256 amount) private returns (address lp) {
        lp = makeAddr(string.concat("lp", vm.toString(++stakers)));

        vm.prank(whitelistAdmin);
        whitelistRegistry.allow(lp);

        deal(address(plUsd), lp, amount, true);

        vm.startPrank(lp);
        plUsd.approve(address(sPlUsd), amount);
        sPlUsd.deposit(amount, lp);
        vm.stopPrank();
    }

    function _default(uint256 amount) private returns (uint256 moved) {
        return _defaultAt(LOAN, amount, 200);
    }

    function _redefaultAt(uint256 loanId, uint256 blockNumber) private returns (uint256 moved) {
        vm.roll(blockNumber);
        uint256 amount = pocket.uncovered(loanId);
        vm.prank(address(loanRegistry));
        return sPlUsd.carveOut(loanId, amount);
    }

    function _redeemAll(address lp) private {
        uint256 shares = sPlUsd.balanceOf(lp);
        vm.prank(lp);
        sPlUsd.redeem(shares, lp, lp);
    }

    function _defaultAt(uint256 loanId, uint256 amount, uint256 blockNumber) private returns (uint256 moved) {
        vm.roll(blockNumber);
        _setOutstanding(loanId, amount);
        _setStatus(loanId, ILoanRegistry.LoanStatus.Default);
        vm.prank(address(loanRegistry));
        return sPlUsd.carveOut(loanId, amount);
    }

    function _cover(uint256 amount) private returns (uint256) {
        vm.prank(address(minter));
        return pocket.cover(amount);
    }

    function _recover(uint256 principal, uint256 interest) private returns (uint256 freed) {
        return _recoverLoan(LOAN, principal, interest);
    }

    function _recoverLoan(uint256 loanId, uint256 principal, uint256 interest) private returns (uint256 freed) {
        _setOutstanding(loanId, outstanding[loanId] - principal);
        if (interest != 0) {
            deal(address(plUsd), address(pocket), plUsd.balanceOf(address(pocket)) + interest, true);
        }

        vm.prank(address(minter));
        return pocket.release(loanId, principal, interest);
    }

    function _writeDown(uint256 loanId, uint256 amount) private returns (uint256 burned, uint256 covered) {
        vm.prank(address(loanRegistry));
        (burned, covered) = pocket.burn(loanId, amount);
        _setOutstanding(loanId, outstanding[loanId] - amount);
    }

    function _reverse(uint256 loanId, uint256 principal, uint256 interest) private {
        _setOutstanding(loanId, outstanding[loanId] + principal);
        vm.prank(address(minter));
        pocket.unrelease(loanId, principal, interest);
    }

    function _setOutstanding(uint256 loanId, uint256 amount) private {
        outstanding[loanId] = amount;
        vm.mockCall(address(loanRegistry), abi.encodeCall(ILoanRegistry.outstanding, (loanId)), abi.encode(amount));
    }

    function _setStatus(uint256 loanId, ILoanRegistry.LoanStatus status) private {
        vm.mockCall(address(loanRegistry), abi.encodeCall(ILoanRegistry.status, (loanId)), abi.encode(status));
    }

    function _close(uint256 loanId) private {
        _setStatus(loanId, ILoanRegistry.LoanStatus.Closed);
    }

    function _unlock() private {
        skip(RELEASE_DELAY);
    }

    function _claim(address holder) private returns (uint256 paid) {
        return _claim(holder, LOAN);
    }

    function _claim(address holder, uint256 loanId) private returns (uint256 paid) {
        vm.prank(holder);
        return pocket.claim(loanId, address(0));
    }

    function _assertCarvedOut(uint256 index, uint256 loanId, uint256 snapshotBlock, uint256 held) private view {
        PocketUpgradeable.CarvedOutLoan memory loan = pocket.carvedOut()[index];
        assertEq(loan.loanId, loanId);
        assertEq(loan.snapshotBlock, snapshotBlock);
        assertEq(loan.held, held);
    }

    function _assertCarvedOutIds(uint256 first, uint256 second, uint256 third) private view {
        PocketUpgradeable.CarvedOutLoan[] memory loans = pocket.carvedOut();
        assertEq(loans.length, 3);
        assertEq(loans[0].loanId, first);
        assertEq(loans[1].loanId, second);
        assertEq(loans[2].loanId, third);
    }

    function _owed(uint256 loanId) private view returns (uint256) {
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(loanId);
        return pocketData.held + pocketData.reserved + pocketData.releasedTotal - pocketData.claimedTotal;
    }

    function _assertBacked() private view {
        assertEq(plUsd.balanceOf(address(pocket)), _owed(LOAN));
    }

    function _assertAllBacked(uint256 first, uint256 second) private view {
        assertEq(plUsd.balanceOf(address(pocket)), _owed(first) + _owed(second));
    }

    function _assertAllBacked(uint256 first, uint256 second, uint256 third) private view {
        assertEq(plUsd.balanceOf(address(pocket)), _owed(first) + _owed(second) + _owed(third));
    }
}
