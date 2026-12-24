// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.34;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

import {ILoanRegistry} from "../src/interfaces/ILoanRegistry.sol";
import {MinterUpgradeable} from "../src/minter/MinterUpgradeable.sol";
import {StakedPipelineUSD} from "../src/StakedPipelineUSD.sol";
import {PocketUpgradeable} from "../src/pocket/PocketUpgradeable.sol";
import {WhitelistAccessedUpgradeable} from "../src/whitelist/WhitelistAccessedUpgradeable.sol";

import {PipelineTestSetUp} from "./PipelineTestSetUp.t.sol";

contract StakedPipelineUSDTest is PipelineTestSetUp {
    uint256 constant UNIT = 1e6;
    uint256 constant YIELD_EPOCH = 30 days;
    uint256 constant SHARE_UNIT = 1e6;

    address public user = makeAddr("user");

    function setUp() public override {
        super.setUp();

        vm.prank(whitelistAdmin);
        whitelistRegistry.allow(user);

        deal(address(plUsd), user, 1_000_000_000, true);

        vm.roll(100);
    }

    function test_setUp() public view {
        assertEq(sPlUsd.authority(), address(authority));
        assertEq(sPlUsd.asset(), address(plUsd));
        assertEq(sPlUsd.pocket(), address(pocket));
        assertEq(sPlUsd.minter(), address(minter));
        assertEq(sPlUsd.decimals(), 12);
    }

    function test_notWhitelistedWithdrawalRecipient(address recipient) public {
        vm.assume(!whitelistRegistry.isAllowed(recipient) && recipient != address(0));

        uint256 depositAmount = plUsd.balanceOf(user);

        vm.prank(user);
        plUsd.approve(address(sPlUsd), depositAmount);

        vm.prank(user);
        uint256 amount = sPlUsd.deposit(depositAmount, user);

        vm.prank(user);
        sPlUsd.transfer(recipient, amount);

        vm.prank(recipient);
        vm.expectRevert(
            abi.encodeWithSelector(WhitelistAccessedUpgradeable.WhitelistAccessedNoAccess.selector, recipient)
        );
        sPlUsd.redeem(amount, recipient, recipient);

        vm.prank(recipient);
        sPlUsd.transfer(user, amount);

        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(WhitelistAccessedUpgradeable.WhitelistAccessedNoAccess.selector, recipient)
        );
        sPlUsd.redeem(amount, recipient, user);
    }

    function test_pauses() public {
        uint256 depositAmount = plUsd.balanceOf(user);

        vm.prank(user);
        plUsd.approve(address(sPlUsd), depositAmount);

        vm.prank(user);
        uint256 shares = sPlUsd.deposit(depositAmount, user);

        vm.prank(pauser);
        sPlUsd.pause();
        assert(sPlUsd.paused());

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(PausableUpgradeable.EnforcedPause.selector));
        sPlUsd.deposit(1, user);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(PausableUpgradeable.EnforcedPause.selector));
        sPlUsd.mint(1, user);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(PausableUpgradeable.EnforcedPause.selector));
        sPlUsd.mintWithMax(1, 1, user);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(PausableUpgradeable.EnforcedPause.selector));
        sPlUsd.withdraw(1, user, user);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(PausableUpgradeable.EnforcedPause.selector));
        sPlUsd.redeem(shares, user, user);

        vm.prank(pauser);
        sPlUsd.unpause();
        assert(!sPlUsd.paused());

        vm.prank(user);
        sPlUsd.redeem(shares, user, user);
    }

    function test_balanceHistory() public {
        uint256 shares = _stake(user, 100 * UNIT);
        address other = makeAddr("other");

        vm.roll(110);
        vm.prank(user);
        sPlUsd.transfer(other, shares / 4);

        vm.roll(120);
        vm.prank(user);
        sPlUsd.redeem(shares / 4, user, user);

        assertEq(sPlUsd.balanceAt(user, 99), 0);
        assertEq(sPlUsd.balanceAt(user, 100), shares);
        assertEq(sPlUsd.balanceAt(user, 109), shares);
        assertEq(sPlUsd.balanceAt(user, 110), shares - shares / 4);
        assertEq(sPlUsd.balanceAt(user, 120), shares / 2);
        assertEq(sPlUsd.balanceAt(user, 1_000), shares / 2);
        assertEq(sPlUsd.balanceAt(other, 109), 0);
        assertEq(sPlUsd.balanceAt(other, 110), shares / 4);
    }

    function test_balanceHistoryKeepsTheLastChangeInABlock() public {
        _stake(user, 100 * UNIT);
        _stake(user, 50 * UNIT);

        assertEq(sPlUsd.balanceAt(user, 100), sPlUsd.balanceOf(user));
        assertEq(sPlUsd.balanceAt(user, 100), 150 * UNIT * SHARE_UNIT);
        assertEq(sPlUsd.balanceAt(user, 99), 0);
    }

    function test_balanceHistoryBeforeUpgrade() public {
        address legacy = makeAddr("legacy");
        address untouched = makeAddr("untouched");
        deal(address(sPlUsd), legacy, 1_000, true);
        deal(address(sPlUsd), untouched, 500, true);

        vm.roll(200);
        vm.prank(legacy);
        sPlUsd.transfer(untouched, 400);

        assertEq(sPlUsd.balanceAt(legacy, 150), 1_000);
        assertEq(sPlUsd.balanceAt(legacy, 200), 600);
        assertEq(sPlUsd.balanceAt(untouched, 150), 500);
        assertEq(sPlUsd.balanceAt(untouched, 200), 900);

        address dormant = makeAddr("dormant");
        deal(address(sPlUsd), dormant, 77, true);
        assertEq(sPlUsd.balanceAt(dormant, 150), 77);
    }

    function test_carveOut() public {
        uint256 shares = _stake(user, 100 * UNIT);

        vm.roll(150);
        vm.prank(pauser);
        sPlUsd.pause();

        vm.expectEmit(address(sPlUsd));
        emit StakedPipelineUSD.CarvedOut(7, 30 * UNIT, 30 * UNIT, 150);

        vm.prank(address(loanRegistry));
        uint256 moved = sPlUsd.carveOut(7, 30 * UNIT);

        assertEq(moved, 30 * UNIT);
        assertEq(plUsd.balanceOf(address(pocket)), 30 * UNIT);
        assertEq(sPlUsd.totalAssets(), 70 * UNIT);
        assertEq(sPlUsd.balanceAt(user, 150), shares);
        _assertOpened(7, 30 * UNIT, 150, shares);
    }

    function test_carveOutReversal() public {
        _stake(user, 100 * UNIT);
        vm.roll(150);
        vm.prank(address(loanRegistry));
        sPlUsd.carveOut(7, 30 * UNIT);

        vm.roll(160);
        uint256 supply = sPlUsd.totalSupply();
        vm.mockCall(address(loanRegistry), abi.encodeCall(loanRegistry.outstanding, (7)), abi.encode(120 * UNIT));
        vm.expectCall(address(minter), abi.encodeCall(MinterUpgradeable.releaseForCarveOut, (90 * UNIT)));
        vm.expectCall(address(pocket), abi.encodeCall(pocket.openReversal, (7, 90 * UNIT, 70 * UNIT, 160, supply)));
        vm.expectEmit(address(sPlUsd));
        emit StakedPipelineUSD.CarvedOut(7, 90 * UNIT, 70 * UNIT, 160);

        vm.prank(address(loanRegistry));
        assertEq(sPlUsd.carveOutReversal(7, 90 * UNIT), 70 * UNIT);
        assertEq(sPlUsd.totalAssets(), 0);

        vm.prank(user);
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDCarveOutBlock.selector);
        sPlUsd.redeem(UNIT, user, user);
    }

    function test_carveOutCapsAtTotalAssets() public {
        uint256 shares = _stake(user, 10 * UNIT);

        vm.prank(address(loanRegistry));
        uint256 moved = sPlUsd.carveOut(1, 25 * UNIT);

        assertEq(moved, 10 * UNIT);
        assertEq(sPlUsd.totalAssets(), 0);
        _assertOpened(1, 10 * UNIT, 100, shares);
    }

    function test_carveOutMovesWhatTheMinterReleasesForIt() public {
        _stake(user, 10 * UNIT);
        _vest(2 * UNIT);
        assertEq(minterReader.pendingYield(), 4 * UNIT);

        vm.roll(150);
        vm.expectCall(address(minter), abi.encodeCall(MinterUpgradeable.releaseForCarveOut, (13 * UNIT)));
        vm.prank(address(loanRegistry));
        uint256 moved = sPlUsd.carveOut(7, 13 * UNIT);

        assertEq(moved, 13 * UNIT);
        assertEq(plUsd.balanceOf(address(pocket)), 13 * UNIT);
        assertEq(sPlUsd.totalAssets(), UNIT);
        assertEq(minterReader.pendingYield(), 0);
    }

    function test_carveOutHasTheYieldReleasedWithTheMinterPaused() public {
        _stake(user, 10 * UNIT);
        _vest(2 * UNIT);

        vm.prank(minterOps);
        minter.pause();

        vm.roll(150);
        vm.prank(address(loanRegistry));
        uint256 moved = sPlUsd.carveOut(7, 25 * UNIT);

        assertEq(moved, 14 * UNIT);
        assertEq(plUsd.balanceOf(address(pocket)), 14 * UNIT);
        assertEq(sPlUsd.totalAssets(), 0);
        assertEq(minterReader.pendingYield(), 0);
    }

    function test_carveOutFreezesShares() public {
        uint256 shares = _stake(user, 100 * UNIT);
        address other = makeAddr("other");
        _stake(other, 10 * UNIT);

        vm.roll(150);
        vm.prank(user);
        sPlUsd.redeem(shares / 10, user, user);
        uint256 atSnapshot = sPlUsd.balanceOf(user);

        vm.prank(address(loanRegistry));
        sPlUsd.carveOut(7, 30 * UNIT);

        assertEq(sPlUsd.balanceAt(user, 150), atSnapshot);

        bytes4 frozen = StakedPipelineUSD.StakedPipelineUSDCarveOutBlock.selector;

        vm.prank(minterOps);
        minter.pause();

        vm.startPrank(user);
        vm.expectRevert(frozen);
        sPlUsd.redeem(UNIT, user, user);
        vm.expectRevert(frozen);
        sPlUsd.withdraw(UNIT, user, user);
        vm.expectRevert(frozen);
        sPlUsd.transfer(other, UNIT);
        sPlUsd.approve(other, UNIT);
        vm.stopPrank();

        deal(address(plUsd), other, 2 * UNIT, true);

        vm.startPrank(other);
        vm.expectRevert(frozen);
        sPlUsd.transferFrom(user, other, UNIT);
        plUsd.approve(address(sPlUsd), 2 * UNIT);
        vm.expectRevert(frozen);
        sPlUsd.deposit(UNIT, other);
        vm.expectRevert(frozen);
        sPlUsd.mint(UNIT, other);
        vm.stopPrank();

        vm.prank(address(loanRegistry));
        sPlUsd.carveOut(8, UNIT);

        vm.prank(minterOps);
        minter.unpause();

        vm.roll(151);
        vm.prank(user);
        sPlUsd.redeem(UNIT, user, user);

        assertEq(sPlUsd.balanceAt(user, 150), atSnapshot);
        assertEq(sPlUsd.balanceOf(user), atSnapshot - UNIT);
    }

    function test_notConfigured() public {
        StakedPipelineUSD bare = _bareVault();
        bytes4 notConfigured = StakedPipelineUSD.StakedPipelineUSDNotConfigured.selector;

        vm.prank(admin);
        vm.expectRevert(notConfigured);
        bare.carveOut(0, 1);

        assertEq(bare.maxDeposit(user), 0);
        assertEq(bare.maxRedeem(user), 0);

        vm.startPrank(user);
        plUsd.approve(address(bare), UNIT);
        vm.expectRevert(notConfigured);
        bare.deposit(UNIT, user);
        vm.expectRevert(notConfigured);
        bare.mint(UNIT, user);
        vm.expectRevert(notConfigured);
        bare.mintWithMax(UNIT, UNIT, user);
        vm.expectRevert(notConfigured);
        bare.withdraw(0, user, user);
        vm.expectRevert(notConfigured);
        bare.redeem(0, user, user);
        vm.stopPrank();
    }

    function test_aDepositReleaseRedeemTakesNoVestedYield() public {
        address holder = makeAddr("holder");
        _stake(holder, 1_000 * UNIT);
        _vest(6 * UNIT);
        assertEq(minterReader.releasableYield(), 6 * UNIT);

        address lp = makeAddr("lp");
        uint256 shares = _stake(lp, 1_000 * UNIT);
        assertEq(minterReader.releasableYield(), 0);
        assertEq(sPlUsd.totalAssets(), 2_006 * UNIT);
        assertEq(minter.releaseYield(), 0);

        vm.prank(lp);
        uint256 out = sPlUsd.redeem(shares, lp, lp);

        _assertRoundedDown(out, 1_000 * UNIT);
        _assertRoundedDown(sPlUsd.convertToAssets(sPlUsd.balanceOf(holder)), 1_006 * UNIT);
    }

    function test_anExitWithoutAReleaseStillGetsTheVestedYield() public {
        address a = makeAddr("a");
        _stake(a, 500 * UNIT);
        _stake(makeAddr("b"), 500 * UNIT);
        _vest(87 * UNIT);
        assertEq(minterReader.releasableYield(), 87 * UNIT);

        uint256 balance = sPlUsd.balanceOf(a);
        vm.prank(a);
        uint256 out = sPlUsd.redeem(balance, a, a);

        _assertRoundedDown(out, 500 * UNIT + 87 * UNIT / 2);
    }

    function test_everyEntryAndExitReleasesFirst() public {
        _stake(user, 100 * UNIT);
        bytes memory release = abi.encodeCall(MinterUpgradeable.releaseYield, ());
        deal(address(plUsd), user, 10 * UNIT, true);
        vm.prank(user);
        plUsd.approve(address(sPlUsd), 10 * UNIT);

        _vest(UNIT);
        assertGt(minterReader.releasableYield(), 0);
        vm.expectCall(address(minter), release);
        vm.prank(user);
        sPlUsd.mint(UNIT, user);
        assertEq(minterReader.releasableYield(), 0);

        _vest(UNIT);
        assertGt(minterReader.releasableYield(), 0);
        vm.expectCall(address(minter), release);
        vm.prank(user);
        sPlUsd.withdraw(UNIT, user, user);
        assertEq(minterReader.releasableYield(), 0);

        _vest(UNIT);
        assertGt(minterReader.releasableYield(), 0);
        vm.expectCall(address(minter), release);
        vm.prank(user);
        sPlUsd.redeem(UNIT, user, user);
        assertEq(minterReader.releasableYield(), 0);

        _vest(UNIT);
        assertGt(minterReader.releasableYield(), 0);
        vm.expectCall(address(minter), release);
        vm.prank(user);
        sPlUsd.deposit(UNIT, user);
        assertEq(minterReader.releasableYield(), 0);
    }

    function test_theMinterStakingIsNotCalledBack() public {
        address lp = makeAddr("lp");
        vm.prank(whitelistAdmin);
        whitelistRegistry.allow(lp);

        vm.expectCall(address(minter), abi.encodeCall(MinterUpgradeable.releaseYield, ()), 0);
        vm.prank(mintCaller);
        minter.recordWireIn(lp, 10 * UNIT, 0, bytes32(uint256(1)));

        assertEq(sPlUsd.balanceOf(lp), 10 * UNIT * SHARE_UNIT);
        assertEq(sPlUsd.totalAssets(), 10 * UNIT);
    }

    function test_entriesAndExitsWaitForAPausedMinter() public {
        uint256 shares = _stake(user, 100 * UNIT);

        vm.prank(minterOps);
        minter.pause();

        vm.startPrank(user);
        plUsd.approve(address(sPlUsd), UNIT);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        sPlUsd.redeem(shares, user, user);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        sPlUsd.deposit(UNIT, user);
        vm.stopPrank();

        vm.prank(minterOps);
        minter.unpause();

        vm.prank(user);
        assertEq(sPlUsd.redeem(shares, user, user), 100 * UNIT);
    }

    function test_maxViewsReportNothingWhileEntriesAndExitsAreBlocked() public {
        uint256 shares = _stake(user, 100 * UNIT);

        vm.prank(minterOps);
        minter.pause();
        _assertMaxViewsZero(user);
        vm.prank(user);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        sPlUsd.redeem(shares, user, user);
        vm.prank(minterOps);
        minter.unpause();

        vm.prank(pauser);
        sPlUsd.pause();
        _assertMaxViewsZero(user);
        vm.prank(user);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        sPlUsd.redeem(shares, user, user);
        vm.prank(pauser);
        sPlUsd.unpause();

        vm.roll(150);
        vm.prank(address(loanRegistry));
        sPlUsd.carveOut(7, 30 * UNIT);
        _assertMaxViewsZero(user);
        vm.prank(user);
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDCarveOutBlock.selector);
        sPlUsd.redeem(shares, user, user);

        vm.roll(151);
        assertEq(sPlUsd.maxDeposit(user), type(uint256).max);
        assertEq(sPlUsd.maxMint(user), type(uint256).max);
        assertEq(sPlUsd.maxRedeem(user), shares);
        _assertRoundedDown(sPlUsd.maxWithdraw(user), 70 * UNIT);
        vm.prank(user);
        _assertRoundedDown(sPlUsd.redeem(shares, user, user), 70 * UNIT);
    }

    function test_pull() public {
        _stake(user, 10 * UNIT);

        vm.prank(pauser);
        sPlUsd.pause();

        vm.expectEmit(address(sPlUsd));
        emit StakedPipelineUSD.Pulled(4 * UNIT, 4 * UNIT);

        vm.prank(address(minter));
        assertEq(sPlUsd.pull(4 * UNIT), 4 * UNIT);

        vm.prank(address(minter));
        assertEq(sPlUsd.pull(20 * UNIT), 6 * UNIT);

        assertEq(plUsd.balanceOf(address(minter)), 10 * UNIT);
        assertEq(sPlUsd.totalAssets(), 0);
    }

    function test_setPocket() public {
        address newPocket = makeAddr("newPocket");

        vm.expectEmit(address(sPlUsd));
        emit StakedPipelineUSD.PocketSet(newPocket);

        vm.prank(admin);
        sPlUsd.setPocket(newPocket);
        assertEq(sPlUsd.pocket(), newPocket);

        vm.startPrank(admin);
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDZeroAddress.selector);
        sPlUsd.setPocket(address(0));
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDSameValue.selector);
        sPlUsd.setPocket(newPocket);
        vm.stopPrank();
    }

    function test_carveOutWithNoSharesMovesNothing() public {
        _stake(user, 10 * UNIT);
        _redeemAll(user);
        deal(address(plUsd), address(sPlUsd), 3 * UNIT, true);
        assertEq(sPlUsd.totalSupply(), 0);

        vm.expectCall(address(minter), abi.encodeWithSelector(MinterUpgradeable.releaseForCarveOut.selector), 0);
        vm.prank(address(loanRegistry));
        assertEq(sPlUsd.carveOut(7, 25 * UNIT), 0);

        assertEq(plUsd.balanceOf(address(pocket)), 0);
        assertEq(sPlUsd.totalAssets(), 3 * UNIT);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(7);
        assertEq(pocketData.snapshotBlock, 100);
        assertEq(pocketData.supplyAtSnapshot, 0);
        assertEq(pocketData.held, 0);
    }

    function test_theFirstDepositIntoAVaultWithNoSharesTakesWhatItHolds() public {
        _stake(user, 10 * UNIT);
        _redeemAll(user);
        _vest(4 * UNIT);
        minter.releaseYield();
        assertEq(sPlUsd.totalSupply(), 0);
        assertEq(sPlUsd.totalAssets(), 4 * UNIT);

        assertEq(sPlUsd.previewDeposit(100 * UNIT), 100 * UNIT * SHARE_UNIT);
        assertEq(sPlUsd.convertToShares(UNIT), UNIT * SHARE_UNIT);
        assertEq(sPlUsd.convertToAssets(UNIT * SHARE_UNIT + 1), UNIT);
        assertEq(sPlUsd.previewMint(UNIT * SHARE_UNIT + 1), UNIT + 1);

        address b = makeAddr("b");
        _stake(b, 100 * UNIT);
        assertEq(sPlUsd.balanceOf(b), 100 * UNIT * SHARE_UNIT);
        _assertRoundedDown(sPlUsd.convertToAssets(sPlUsd.balanceOf(b)), 104 * UNIT);

        address c = makeAddr("c");
        _stake(c, 5 * UNIT);
        _assertRoundedDown(sPlUsd.convertToAssets(sPlUsd.balanceOf(c)), 5 * UNIT);
    }

    function test_mintIntoAVaultWithNoSharesTakesWhatItHolds() public {
        deal(address(plUsd), address(sPlUsd), 4 * UNIT, true);

        vm.startPrank(user);
        plUsd.approve(address(sPlUsd), 10 * UNIT);
        assertEq(sPlUsd.mint(10 * UNIT * SHARE_UNIT, user), 10 * UNIT);
        vm.stopPrank();

        _assertRoundedDown(sPlUsd.convertToAssets(sPlUsd.balanceOf(user)), 14 * UNIT);
    }

    function test_aDepositTooSmallForAShareIsRefused() public {
        bytes4 zeroShares = StakedPipelineUSD.StakedPipelineUSDZeroShares.selector;

        vm.startPrank(user);
        plUsd.approve(address(sPlUsd), UNIT);
        vm.expectRevert(zeroShares);
        sPlUsd.deposit(0, user);
        sPlUsd.deposit(1, user);
        vm.stopPrank();

        deal(address(plUsd), address(sPlUsd), 10 * UNIT + 1, true);
        assertEq(sPlUsd.previewDeposit(1), 0);

        vm.startPrank(user);
        vm.expectRevert(zeroShares);
        sPlUsd.deposit(1, user);
        assertGt(sPlUsd.deposit(100, user), 0);
        vm.stopPrank();
    }

    function test_aMintOfNoSharesIsRefused() public {
        vm.prank(user);
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDZeroShares.selector);
        sPlUsd.mint(0, user);
    }

    function test_setMinter() public {
        address newMinter = makeAddr("newMinter");

        vm.expectEmit(address(sPlUsd));
        emit StakedPipelineUSD.MinterSet(newMinter);

        vm.prank(admin);
        sPlUsd.setMinter(newMinter);
        assertEq(sPlUsd.minter(), newMinter);

        vm.startPrank(admin);
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDZeroAddress.selector);
        sPlUsd.setMinter(address(0));
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDSameValue.selector);
        sPlUsd.setMinter(newMinter);
        vm.stopPrank();
    }

    function test_loanDefaultCarvesOut() public {
        uint256 shares = _stake(user, 100 * UNIT);

        ILoanRegistry.ImmutableLoanData memory economics = ILoanRegistry.ImmutableLoanData({
            borrowerRef: bytes32(0),
            originalFacilitySize: 40 * UNIT,
            originalSeniorTranche: 40 * UNIT,
            originalEquityTranche: 0,
            originalOfftakerPrice: 40 * UNIT,
            seniorInterestRate: 100_000,
            originationDate: uint64(vm.getBlockTimestamp()),
            originalMaturityDate: uint64(vm.getBlockTimestamp() + 365 days)
        });

        vm.prank(loanRegistryManager);
        uint256 loanId = loanRegistry.drawLoan("metadataURI", economics);

        vm.prank(address(minter));
        loanRegistry.disburse(loanId, 30 * UNIT, 0);

        vm.roll(150);
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);

        assertEq(plUsd.balanceOf(address(pocket)), 30 * UNIT);
        assertEq(sPlUsd.totalAssets(), 70 * UNIT);
        _assertOpened(loanId, 30 * UNIT, 150, shares);

        vm.prank(user);
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDCarveOutBlock.selector);
        sPlUsd.redeem(UNIT, user, user);
    }

    function test_viewsPriceWithTheYieldTheCallWouldRelease() public {
        address holder = makeAddr("holder");
        uint256 shares = _stake(holder, 1_000 * UNIT);
        _vest(30 * UNIT);

        assertEq(plUsd.balanceOf(address(sPlUsd)), 1_000 * UNIT);
        assertEq(sPlUsd.totalAssets(), 1_030 * UNIT);
        _assertRoundedDown(sPlUsd.convertToAssets(shares), 1_030 * UNIT);
        _assertRoundedDown(sPlUsd.maxWithdraw(holder), 1_030 * UNIT);
        assertEq(sPlUsd.previewRedeem(shares), sPlUsd.convertToAssets(shares));
        assertEq(sPlUsd.previewDeposit(103 * UNIT), sPlUsd.convertToShares(103 * UNIT));
        assertEq(minterReader.releasableYield(), 30 * UNIT);
    }

    function test_previewDepositAndPreviewMintMatchTheCall() public {
        _stake(makeAddr("holder"), 1_000 * UNIT);
        _vest(30 * UNIT);
        vm.prank(user);
        plUsd.approve(address(sPlUsd), type(uint256).max);

        uint256 quoted = sPlUsd.previewDeposit(100 * UNIT);
        vm.prank(user);
        assertEq(sPlUsd.deposit(100 * UNIT, user), quoted);

        _vest(30 * UNIT);
        uint256 shares = 100 * UNIT * SHARE_UNIT;
        uint256 cost = sPlUsd.previewMint(shares);
        uint256 before = plUsd.balanceOf(user);
        vm.prank(user);
        assertEq(sPlUsd.mint(shares, user), cost);
        assertEq(plUsd.balanceOf(user), before - cost);
    }

    function test_previewRedeemPreviewWithdrawAndMaxWithdrawMatchTheCall() public {
        address holder = makeAddr("holder");
        uint256 shares = _stake(holder, 1_000 * UNIT);
        _vest(30 * UNIT);

        uint256 quoted = sPlUsd.previewRedeem(shares / 2);
        vm.prank(holder);
        assertEq(sPlUsd.redeem(shares / 2, holder, holder), quoted);

        _vest(30 * UNIT);
        quoted = sPlUsd.previewWithdraw(100 * UNIT);
        vm.prank(holder);
        assertEq(sPlUsd.withdraw(100 * UNIT, holder, holder), quoted);

        _vest(30 * UNIT);
        uint256 max = sPlUsd.maxWithdraw(holder);
        uint256 before = plUsd.balanceOf(holder);
        vm.prank(holder);
        sPlUsd.withdraw(max, holder, holder);
        assertEq(plUsd.balanceOf(holder), before + max);

        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector, holder, 1, 0));
        sPlUsd.withdraw(1, holder, holder);
    }

    function test_viewsPriceWithWhatTheVaultHoldsBeforeTheMinterIsSet() public {
        StakedPipelineUSD bare = _bareVault();
        deal(address(plUsd), address(bare), 5 * UNIT, true);

        assertEq(bare.totalAssets(), 5 * UNIT);
        assertEq(bare.previewDeposit(UNIT), UNIT * SHARE_UNIT);
        assertEq(bare.previewMint(UNIT * SHARE_UNIT), UNIT);
    }

    function test_mintWithMaxTakesOnlyTheCost() public {
        _stake(makeAddr("holder"), 1_000 * UNIT);
        _vest(30 * UNIT);
        uint256 shares = 100 * UNIT * SHARE_UNIT;
        uint256 cost = sPlUsd.previewMint(shares);
        assertGt(cost, 100 * UNIT);
        uint256 max = cost + 5 * UNIT;

        vm.startPrank(user);
        plUsd.approve(address(sPlUsd), max);
        assertEq(sPlUsd.mintWithMax(shares, max, user), cost);
        vm.stopPrank();

        assertEq(sPlUsd.balanceOf(user), shares);
        assertEq(plUsd.balanceOf(user), 1_000 * UNIT - cost);
        assertEq(plUsd.allowance(user, address(sPlUsd)), 5 * UNIT);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 1_030 * UNIT + cost);
    }

    function test_mintWithMaxRefusesACostAboveMax() public {
        _stake(makeAddr("holder"), 1_000 * UNIT);
        _vest(30 * UNIT);
        uint256 shares = 100 * UNIT * SHARE_UNIT;
        uint256 cost = sPlUsd.previewMint(shares);

        vm.startPrank(user);
        plUsd.approve(address(sPlUsd), cost);
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDMaxAssetsExceeded.selector);
        sPlUsd.mintWithMax(shares, cost - 1, user);
        assertEq(sPlUsd.balanceOf(user), 0);

        assertEq(sPlUsd.mintWithMax(shares, cost, user), cost);
        vm.stopPrank();
        assertEq(plUsd.balanceOf(user), 1_000 * UNIT - cost);
    }

    function test_aMintApprovedForTheQuoteIsRefusedOnceMoreYieldVests() public {
        _stake(makeAddr("holder"), 1_000 * UNIT);
        _vest(30 * UNIT);
        uint256 shares = 100 * UNIT * SHARE_UNIT;
        uint256 quote = sPlUsd.previewMint(shares);

        skip(1);
        uint256 cost = sPlUsd.previewMint(shares);
        assertGt(cost, quote);

        vm.startPrank(user);
        plUsd.approve(address(sPlUsd), quote);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(sPlUsd), quote, cost)
        );
        sPlUsd.mint(shares, user);

        plUsd.approve(address(sPlUsd), quote + quote / 100);
        assertEq(sPlUsd.mintWithMax(shares, quote + quote / 100, user), cost);
        vm.stopPrank();
    }

    function test_aLossThatEmptiesTheVaultRefusesEntries() public {
        address lp = _afterLoss(1_000 * UNIT);
        assertEq(sPlUsd.totalAssets(), 0);
        assertGt(sPlUsd.balanceOf(lp), 0);
        _assertEntriesRefused(user);

        deal(address(plUsd), address(minter), 10 * UNIT, true);
        vm.startPrank(address(minter));
        plUsd.approve(address(sPlUsd), 10 * UNIT);
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDVaultImpaired.selector);
        sPlUsd.deposit(10 * UNIT, user);
        vm.stopPrank();
    }

    function test_aDefaultThatEmptiesTheVaultRefusesEntriesAfterItsBlock() public {
        _stake(makeAddr("lp"), 1_000 * UNIT);
        vm.roll(150);
        vm.prank(address(loanRegistry));
        assertEq(sPlUsd.carveOut(1, 1_000 * UNIT), 1_000 * UNIT);

        vm.roll(151);
        _assertEntriesRefused(user);
    }

    function test_theFloorIsOnePercentOfPar() public {
        _afterLoss(990 * UNIT + 1);
        assertEq(sPlUsd.totalAssets(), 10 * UNIT - 1);
        _assertEntriesRefused(user);

        deal(address(plUsd), address(sPlUsd), 10 * UNIT, true);
        assertEq(sPlUsd.maxDeposit(user), type(uint256).max);
        assertEq(sPlUsd.maxMint(user), type(uint256).max);

        vm.startPrank(user);
        plUsd.approve(address(sPlUsd), 990 * UNIT);
        sPlUsd.deposit(990 * UNIT, user);
        vm.stopPrank();
        _assertRoundedDown(sPlUsd.convertToAssets(sPlUsd.balanceOf(user)), 990 * UNIT);
        assertEq(sPlUsd.balanceOf(user) * 100 / sPlUsd.totalSupply(), 98);
    }

    function test_yieldTheEntryWouldReleaseCountsTowardsTheFloor() public {
        _afterLoss(1_000 * UNIT);
        uint256 epoch1 = (vm.getBlockTimestamp() / YIELD_EPOCH + 1) * YIELD_EPOCH;
        _mintYield(20 * UNIT);

        vm.warp(epoch1 + YIELD_EPOCH / 2 - 1);
        assertLt(minterReader.releasableYield(), 10 * UNIT);
        _assertEntriesRefused(user);

        vm.warp(epoch1 + YIELD_EPOCH / 2);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 0);
        assertEq(sPlUsd.maxDeposit(user), type(uint256).max);
        assertEq(sPlUsd.maxMint(user), type(uint256).max);

        vm.startPrank(user);
        plUsd.approve(address(sPlUsd), 100 * UNIT);
        sPlUsd.deposit(100 * UNIT, user);
        vm.stopPrank();
        assertEq(plUsd.balanceOf(address(sPlUsd)), 110 * UNIT);
    }

    function test_exitsStayOpenWhileImpaired() public {
        address a = makeAddr("a");
        address b = makeAddr("b");
        uint256 shares = _stake(a, 500 * UNIT);
        _stake(b, 500 * UNIT);
        vm.prank(address(minter));
        sPlUsd.pull(995 * UNIT);
        assertEq(sPlUsd.maxDeposit(a), 0);

        vm.prank(a);
        _assertRoundedDown(sPlUsd.redeem(shares, a, a), 5 * UNIT / 2);
        uint256 max = sPlUsd.maxWithdraw(b);
        _assertRoundedDown(max, 5 * UNIT / 2);
        vm.prank(b);
        sPlUsd.withdraw(max, b, b);
    }

    function test_anEmptyVaultWithNoSharesIsNotImpaired() public {
        assertEq(sPlUsd.maxDeposit(user), type(uint256).max);
        assertEq(sPlUsd.maxMint(user), type(uint256).max);
        _stake(user, 100);
    }

    function test_theFloorAppliesFromOnePlUsdUnit() public {
        _emptiedWithSupply(100 * SHARE_UNIT);
        _assertEntriesRefused(user);

        deal(address(plUsd), address(sPlUsd), 1, true);
        assertEq(sPlUsd.maxDeposit(user), type(uint256).max);
        _stake(user, 100);
    }

    function test_anEmptiedVaultWithAFloorUnderOneUnitRefusesEntries() public {
        _emptiedWithSupply(100 * SHARE_UNIT - 1);
        _assertEntriesRefused(user);
    }

    function test_anEmptiedVaultStaysOpenOnlyIfNoDepositCanImpairIt() public {
        uint256 snapshot = vm.snapshotState();
        _emptiedWithSupply(99 * SHARE_UNIT);
        _assertEntriesRefused(user);
        vm.revertToState(snapshot);
        _emptiedWithSupply(99 * SHARE_UNIT / 2 + 1);
        _assertEntriesRefused(user);
        vm.revertToState(snapshot);
        _assertADepositKeepsItOpen(99 * SHARE_UNIT / 2, 1);
        vm.revertToState(snapshot);
        _assertADepositKeepsItOpen(99 * SHARE_UNIT / 2, 10_000_000 * UNIT);
        vm.revertToState(snapshot);
        _assertADepositKeepsItOpen(1, 10_000_000 * UNIT);
    }

    function test_exitsBelowParThatLeaveAFewSharesAndNoPlUsdKeepItOpen() public {
        address a = makeAddr("a");
        address b = makeAddr("b");
        _stake(a, 500 * UNIT);
        uint256 bShares = _stake(b, 500 * UNIT);
        vm.prank(address(minter));
        sPlUsd.pull(500 * UNIT);
        _redeemAll(a);
        vm.prank(b);
        sPlUsd.redeem(bShares - 1, b, b);
        assertEq(sPlUsd.totalSupply(), 1);
        assertEq(sPlUsd.totalAssets(), 0);

        assertEq(sPlUsd.maxDeposit(b), type(uint256).max);
        assertEq(sPlUsd.maxMint(b), type(uint256).max);
        uint256 shares = _stake(user, 1_000 * UNIT);
        _assertRoundedDown(sPlUsd.convertToAssets(shares), 1_000 * UNIT);
    }

    function _bareVault() private returns (StakedPipelineUSD) {
        StakedPipelineUSD implementation = new StakedPipelineUSD();
        bytes memory data =
            abi.encodeCall(StakedPipelineUSD.initialize, (IERC20(address(plUsd)), address(authority), 6));
        return StakedPipelineUSD(address(new ERC1967Proxy(address(implementation), data)));
    }

    function _afterLoss(uint256 loss) private returns (address lp) {
        lp = makeAddr("lp");
        _stake(lp, 1_000 * UNIT);
        vm.prank(address(minter));
        sPlUsd.pull(loss);
    }

    function _emptiedWithSupply(uint256 supply) private {
        address lp = makeAddr("lp");
        vm.prank(whitelistAdmin);
        whitelistRegistry.allow(lp);
        deal(address(plUsd), lp, UNIT, true);

        vm.startPrank(lp);
        plUsd.approve(address(sPlUsd), UNIT);
        sPlUsd.mint(supply, lp);
        vm.stopPrank();

        vm.prank(address(minter));
        sPlUsd.pull(UNIT);
        assertEq(sPlUsd.totalSupply(), supply);
        assertEq(sPlUsd.totalAssets(), 0);
    }

    function _assertEntriesRefused(address who) private {
        assertEq(sPlUsd.maxDeposit(who), 0);
        assertEq(sPlUsd.maxMint(who), 0);

        bytes4 impaired = StakedPipelineUSD.StakedPipelineUSDVaultImpaired.selector;
        vm.startPrank(who);
        vm.expectRevert(impaired);
        sPlUsd.deposit(100, who);
        vm.expectRevert(impaired);
        sPlUsd.deposit(1_000 * UNIT, who);
        vm.expectRevert(impaired);
        sPlUsd.mint(UNIT * SHARE_UNIT, who);
        vm.expectRevert(impaired);
        sPlUsd.mintWithMax(UNIT * SHARE_UNIT, 2 * UNIT, who);
        vm.stopPrank();
        assertEq(sPlUsd.balanceOf(who), 0);
    }

    function _assertMaxViewsZero(address who) private view {
        assertEq(sPlUsd.maxDeposit(who), 0);
        assertEq(sPlUsd.maxMint(who), 0);
        assertEq(sPlUsd.maxWithdraw(who), 0);
        assertEq(sPlUsd.maxRedeem(who), 0);
    }

    function _assertADepositKeepsItOpen(uint256 supply, uint256 amount) private {
        _emptiedWithSupply(supply);
        assertEq(sPlUsd.maxDeposit(user), type(uint256).max);

        uint256 shares = _stake(makeAddr("depositor"), amount);
        assertGe(sPlUsd.convertToAssets(shares) + 1, amount);
        assertEq(sPlUsd.maxDeposit(user), type(uint256).max);

        vm.prank(mintCaller);
        minter.recordWireIn(user, UNIT, 0, bytes32(uint256(1)));
    }

    function _redeemAll(address lp) private {
        uint256 shares = sPlUsd.balanceOf(lp);
        vm.prank(lp);
        sPlUsd.redeem(shares, lp, lp);
    }

    function _vest(uint256 amount) private {
        uint256 epoch = vm.getBlockTimestamp() / YIELD_EPOCH;
        _mintYield(2 * amount);
        vm.warp((epoch + 1) * YIELD_EPOCH + YIELD_EPOCH / 2);
    }

    function _assertRoundedDown(uint256 actual, uint256 expected) private pure {
        assertLe(actual, expected);
        assertLe(expected - actual, 1);
    }

    function _stake(address lp, uint256 amount) private returns (uint256 shares) {
        if (!whitelistRegistry.isAllowed(lp)) {
            vm.prank(whitelistAdmin);
            whitelistRegistry.allow(lp);
        }
        deal(address(plUsd), lp, amount, true);

        vm.startPrank(lp);
        plUsd.approve(address(sPlUsd), amount);
        shares = sPlUsd.deposit(amount, lp);
        vm.stopPrank();
    }

    function _assertOpened(uint256 loanId, uint256 amount, uint256 snapshotBlock, uint256 supplyAtSnapshot)
        private
        view
    {
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(loanId);
        assertEq(pocketData.held, amount);
        assertEq(pocketData.snapshotBlock, snapshotBlock);
        assertEq(pocketData.supplyAtSnapshot, supplyAtSnapshot);
    }
}
