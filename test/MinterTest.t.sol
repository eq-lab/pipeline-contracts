// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.34;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {IAccessManaged} from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";

import {IDealTokenFactory} from "../src/interfaces/IDealTokenFactory.sol";
import {DealToken} from "../src/dealTokenFactory/DealToken.sol";
import {DealTokenFactoryUpgradeable} from "../src/dealTokenFactory/DealTokenFactoryUpgradeable.sol";
import {ILoanRegistry} from "../src/interfaces/ILoanRegistry.sol";
import {LoanRegistryUpgradeable} from "../src/loanRegistry/LoanRegistryUpgradeable.sol";
import {IPocket} from "../src/interfaces/IPocket.sol";
import {IStakedPipelineUSD} from "../src/interfaces/IStakedPipelineUSD.sol";
import {RateLimiterUpgradeable} from "../src/depositManager/RateLimiterUpgradeable.sol";
import {MinterUpgradeable} from "../src/minter/MinterUpgradeable.sol";
import {YieldVesting} from "../src/minter/YieldVesting.sol";
import {PocketUpgradeable} from "../src/pocket/PocketUpgradeable.sol";
import {StakedPipelineUSD} from "../src/StakedPipelineUSD.sol";
import {WhitelistAccessedUpgradeable} from "../src/whitelist/WhitelistAccessedUpgradeable.sol";

import {PipelineTestSetUp} from "./PipelineTestSetUp.t.sol";

contract MinterTest is PipelineTestSetUp {
    uint256 constant YEAR = 31557600;
    uint256 constant SENIOR_TRANCHE = 1_000_000_000;
    uint256 constant YIELD_EPOCH = 30 days;
    uint256 constant FEE_DELAY = 14 days;
    uint256 constant SHARE_UNIT = 1e6;
    uint256 constant UNIT = 1e6;

    uint256 lps;

    function test_setUp() public view {
        assertEq(minter.authority(), address(authority));
        assertEq(address(minterReader.minter()), address(minter));

        MinterUpgradeable.AddressesConfig memory config = minterReader.addressesConfig();
        assertEq(config.plUsd, address(plUsd));
        assertEq(config.stakedPlUsd, address(sPlUsd));
        assertEq(config.loanRegistry, address(loanRegistry));
        assertEq(config.pocket, address(pocket));
        assertEq(config.usdc, address(usdc));
        assertEq(config.treasury, treasury);
        assertEq(config.factory, address(dealTokenFactory));

        assertEq(minter.rateLimitConfig().txLimit, minterRateLimitConfig.txLimit);
        assertEq(minterReader.bankCash(), 0);
        assertEq(minterReader.custodians().length, 1);
        assertEq(minterReader.custodians()[0], yieldCustody);
        (address source, address destination) = minterReader.yieldCustodians();
        assertEq(source, yieldSource);
        assertEq(destination, yieldCustody);
    }

    function test_setters() public {
        address other = makeAddr("other");
        address[] memory custodians = new address[](2);
        custodians[0] = makeAddr("custodianA");
        custodians[1] = makeAddr("custodianB");

        vm.startPrank(admin);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.TreasurySet(other);
        minter.setTreasury(other);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.CustodiansSet(custodians);
        minter.setCustodians(custodians);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.YieldCustodiansSet(other, custodians[1]);
        minter.setYieldCustodians(other, custodians[1]);

        vm.expectRevert(MinterUpgradeable.MinterZeroAddress.selector);
        minter.setYieldCustodians(address(0), custodians[1]);
        vm.expectRevert(MinterUpgradeable.MinterZeroAddress.selector);
        minter.setYieldCustodians(other, address(0));
        vm.expectRevert(MinterUpgradeable.MinterSameValue.selector);
        minter.setYieldCustodians(other, other);

        vm.stopPrank();

        MinterUpgradeable.AddressesConfig memory config = minterReader.addressesConfig();
        assertEq(config.treasury, other);
        assertEq(minterReader.custodians(), custodians);
        (address source, address destination) = minterReader.yieldCustodians();
        assertEq(source, other);
        assertEq(destination, custodians[1]);
    }

    function test_settersReverts() public {
        address[] memory custodians = new address[](1);

        vm.startPrank(admin);

        vm.expectRevert(MinterUpgradeable.MinterZeroAddress.selector);
        minter.setTreasury(address(0));
        vm.expectRevert(MinterUpgradeable.MinterSameValue.selector);
        minter.setTreasury(treasury);

        vm.expectRevert(MinterUpgradeable.MinterZeroAddress.selector);
        minter.setCustodians(custodians);

        vm.stopPrank();
    }

    function test_recordWireInStakesForLp() public {
        address lp = _newLp();

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.WireInRecorded(0, lp, 500, 7, _h(1));

        vm.prank(mintCaller);
        uint256 id = minter.recordWireIn(lp, 500, 7, _h(1));

        assertEq(minterReader.bankCash(), 500);
        assertEq(sPlUsd.balanceOf(lp), 500 * SHARE_UNIT);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 500);
        assertEq(plUsd.balanceOf(address(minter)), 0);
        assertTrue(minterReader.refHashSeen(_h(1)));

        MinterUpgradeable.WireIn memory wire = minterReader.wireIn(id);
        assertEq(uint8(wire.status), uint8(MinterUpgradeable.WireInStatus.Direct));
        assertEq(wire.amount, 500);
        _assertBacked();
    }

    function test_recordWireInEscrows() public {
        uint256 id = _escrow(500, 1);

        assertEq(plUsd.balanceOf(address(minter)), 500);
        assertEq(minterReader.bankCash(), 500);
        assertEq(uint8(minterReader.wireIn(id).status), uint8(MinterUpgradeable.WireInStatus.Escrowed));
        _assertBacked();
    }

    function test_recordWireInReverts() public {
        address stranger = makeAddr("stranger");

        vm.prank(mintCaller);
        vm.expectRevert(MinterUpgradeable.MinterInvalidAmount.selector);
        minter.recordWireIn(address(minter), 0, 0, _h(1));

        vm.prank(mintCaller);
        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterReceiverNotAllowed.selector, stranger));
        minter.recordWireIn(stranger, 500, 0, _h(1));

        _escrow(500, 1);

        vm.prank(mintCaller);
        vm.expectRevert(MinterUpgradeable.MinterRefHashSeen.selector);
        minter.recordWireIn(address(minter), 500, 0, _h(1));
    }

    function test_everyBookingRefusesZeroRef() public {
        uint256 loanId = _loanReadyToRepay();
        ILoanRegistry.RepaymentData memory repaymentData = _repaymentData();
        uint256 repaymentId = _repay(loanId, 3);
        uint256 escrowId = _escrow(500, 4);
        address lp = _holderOutsideVault(300, 5);
        vm.startPrank(lp);
        plUsd.approve(address(minter), 300);
        uint256 wireOutId = minter.requestWireOut(300);
        vm.stopPrank();
        vm.prank(minterOps);
        uint256 rampId = minter.openRamp(MinterUpgradeable.RampDirection.BankToUsdc, 100, _h(6));

        bytes4 missing = MinterUpgradeable.MinterMissingRef.selector;

        vm.startPrank(mintCaller);
        vm.expectRevert(missing);
        minter.recordWireIn(address(minter), 10, 0, bytes32(0));
        vm.expectRevert(missing);
        minter.repay(loanId, repaymentData, 0, bytes32(0), 0);
        vm.expectRevert(missing);
        minter.mintYield(1, bytes32(0));
        vm.stopPrank();

        vm.startPrank(minterOps);
        vm.expectRevert(missing);
        minter.returnWireIn(escrowId, bytes32(0));
        vm.expectRevert(missing);
        minter.disburse(loanId, 10, 0, bytes32(0));
        vm.expectRevert(missing);
        minter.reverseDisburse(loanId, SENIOR_TRANCHE, bytes32(0), 0);
        vm.expectRevert(missing);
        minter.reverseRepay(loanId, repaymentId, bytes32(0));
        vm.expectRevert(missing);
        minter.settleWireOut(wireOutId, 300, 0, bytes32(0));
        vm.expectRevert(missing);
        minter.openRamp(MinterUpgradeable.RampDirection.BankToUsdc, 1, bytes32(0));
        vm.expectRevert(missing);
        minter.closeRamp(rampId, 100, bytes32(0));
        vm.expectRevert(missing);
        minter.recordExpense(1, 0, bytes32(0));
        vm.expectRevert(missing);
        minter.recordCorrection(1, bytes32(0), 0);
        vm.expectRevert(missing);
        minter.correctVaultMint(1, bytes32(0));
        vm.stopPrank();
    }

    function test_aRetriedBookingLandsOncePerRefHash() public {
        _escrow(5, 1);
        bytes4 seen = MinterUpgradeable.MinterRefHashSeen.selector;

        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterInsufficientBankCash.selector, 10, 5));
        minter.recordExpense(10, 0, _h(7));
        assertFalse(minterReader.refHashSeen(_h(7)));

        _escrow(100, 2);
        vm.prank(minterOps);
        minter.recordExpense(10, 0, _h(7));
        vm.prank(minterOps);
        vm.expectRevert(seen);
        minter.recordExpense(10, 0, _h(7));
        assertEq(minterReader.bankCash(), 95);

        uint256 loanId = _drawLoan();
        _disburse(loanId, 40, 8);
        vm.prank(minterOps);
        vm.expectRevert(seen);
        minter.disburse(loanId, 40, 0, _h(8));
        assertEq(loanRegistry.outstanding(loanId), 40);

        vm.prank(minterOps);
        minter.openRamp(MinterUpgradeable.RampDirection.BankToUsdc, 50, _h(10));
        vm.prank(minterOps);
        vm.expectRevert(seen);
        minter.openRamp(MinterUpgradeable.RampDirection.BankToUsdc, 50, _h(10));
        assertEq(minterReader.bankCash(), 5);
        assertEq(minterReader.inFlight(), 50);
    }

    function test_mintBudget() public {
        vm.startPrank(admin);
        minter.decreaseTxLimit(1_000);
        minter.decreaseWindowLimit(1_500);
        vm.stopPrank();

        vm.prank(mintCaller);
        vm.expectRevert(RateLimiterUpgradeable.RateLimiterExceedsTxLimit.selector);
        minter.recordWireIn(address(minter), 1_001, 0, _h(1));

        _escrow(1_000, 2);

        vm.prank(mintCaller);
        vm.expectRevert(RateLimiterUpgradeable.RateLimiterExceedsWindowLimit.selector);
        minter.recordWireIn(address(minter), 1_000, 0, _h(3));

        skip(1 days);
        _escrow(1_000, 4);
    }

    function test_assignWireIn() public {
        uint256 id = _escrow(500, 1);
        address lp = _newLp();

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.WireInAssigned(id, lp);

        vm.prank(minterOps);
        minter.assignWireIn(id, lp);

        assertEq(sPlUsd.balanceOf(lp), 500 * SHARE_UNIT);
        assertEq(plUsd.balanceOf(address(minter)), 0);

        assertEq(uint8(minterReader.wireIn(id).status), uint8(MinterUpgradeable.WireInStatus.Assigned));

        vm.prank(minterOps);
        vm.expectRevert(MinterUpgradeable.MinterWrongWireStatus.selector);
        minter.assignWireIn(id, lp);
    }

    function test_returnWireIn() public {
        uint256 id = _escrow(500, 1);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.WireInReturned(id, 500, _h(8));

        vm.prank(minterOps);
        minter.returnWireIn(id, _h(8));

        assertEq(plUsd.balanceOf(address(minter)), 0);
        assertEq(plUsd.totalSupply(), 0);
        assertEq(minterReader.bankCash(), 0);

        assertEq(uint8(minterReader.wireIn(id).status), uint8(MinterUpgradeable.WireInStatus.Returned));

        vm.prank(minterOps);
        vm.expectRevert(MinterUpgradeable.MinterWrongWireStatus.selector);
        minter.returnWireIn(id, _h(9));

        (, uint256 directId) = _wireInLp(500, 2);

        vm.prank(minterOps);
        vm.expectRevert(MinterUpgradeable.MinterWrongWireStatus.selector);
        minter.returnWireIn(directId, _h(10));
    }

    function test_bankCashNeverBelowZero() public {
        uint256 id = _escrow(500, 1);
        _disburse(_drawLoan(), 500, 2);
        assertEq(minterReader.bankCash(), 0);

        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterInsufficientBankCash.selector, 500, 0));
        minter.returnWireIn(id, _h(3));
    }

    function test_disburse() public {
        _escrow(500, 1);
        uint256 loanId = _drawLoan();

        vm.expectCall(address(dealTokenFactory), abi.encodeCall(IDealTokenFactory.syncDebt, (loanId)));
        vm.expectEmit(address(minter));
        emit MinterUpgradeable.CashDisbursed(loanId, 0, 300, 5, _h(2));

        vm.prank(minterOps);
        uint256 entryId = minter.disburse(loanId, 300, 5, _h(2));

        assertEq(minterReader.bankCash(), 200);
        assertEq(loanRegistry.outstanding(loanId), 300);
        assertEq(DealToken(dealTokenFactory.deal(loanId).debt).balanceOf(capitalWallet), 300);

        MinterUpgradeable.Disbursement memory entry = minterReader.disbursement(entryId);
        assertEq(entry.loanId, loanId);
        assertEq(entry.amount, 300);
        assertFalse(entry.reversed);
        _assertBacked();
    }

    function test_disburseRejectsMoreThanBankCash() public {
        _escrow(100, 1);
        uint256 loanId = _drawLoan();

        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterInsufficientBankCash.selector, 101, 100));
        minter.disburse(loanId, 101, 0, _h(2));
    }

    function test_disburseRevertsWhenSyncFails() public {
        _escrow(500, 1);
        uint256 loanId = _drawUnregisteredLoan();

        vm.prank(minterOps);
        vm.expectRevert(
            abi.encodeWithSelector(DealTokenFactoryUpgradeable.DealTokenFactoryNotRegistered.selector, loanId)
        );
        minter.disburse(loanId, 300, 0, _h(2));
    }

    function test_reverseDisburse() public {
        _escrow(500, 1);
        uint256 loanId = _drawLoan();
        uint256 entryId = _disburse(loanId, 300, 2);

        vm.prank(minterOps);
        vm.expectRevert(MinterUpgradeable.MinterWrongEntry.selector);
        minter.reverseDisburse(loanId, 299, _h(3), entryId);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.CashDisbursementReversed(loanId, entryId + 1, entryId, 300, _h(3));

        vm.prank(minterOps);
        minter.reverseDisburse(loanId, 300, _h(3), entryId);

        assertEq(minterReader.bankCash(), 500);
        assertEq(loanRegistry.outstanding(loanId), 0);
        assertTrue(minterReader.disbursement(entryId).reversed);

        vm.prank(minterOps);
        vm.expectRevert(MinterUpgradeable.MinterAlreadyReversed.selector);
        minter.reverseDisburse(loanId, 300, _h(4), entryId);

        vm.prank(minterOps);
        vm.expectRevert(MinterUpgradeable.MinterWrongEntry.selector);
        minter.reverseDisburse(loanId, 300, _h(5), entryId + 1);
        _assertBacked();
    }

    function test_reverseDisburseNamedEntry() public {
        _escrow(500, 1);
        uint256 loanId = _drawLoan();
        uint256 first = _disburse(loanId, 100, 2);
        uint256 second = _disburse(loanId, 50, 3);

        vm.prank(minterOps);
        minter.reverseDisburse(loanId, 100, _h(4), first);

        assertTrue(minterReader.disbursement(first).reversed);
        assertFalse(minterReader.disbursement(second).reversed);
        assertEq(loanRegistry.outstanding(loanId), 50);
    }

    function test_reverseDisburseTakesBackTheNamedEntrysInterest() public {
        _escrow(SENIOR_TRANCHE, 1);
        uint256 loanId = _drawLoan();
        uint256 half = SENIOR_TRANCHE / 2;
        uint256 first = _disburse(loanId, half, 2);
        skip(1 days);
        _disburse(loanId, half, 3);
        skip(1 days);

        vm.prank(minterOps);
        minter.reverseDisburse(loanId, half, _h(4), first);

        uint256 remainingEarned = Math.ceilDiv(1 days * 100_000 * half, YEAR * 1e6);
        assertApproxEqAbs(loanRegistry.loanMoney(loanId).accruedInterest, remainingEarned, 2);
    }

    function test_repayLiveLoan() public {
        uint256 loanId = _loanReadyToRepay();
        uint256 vaultBefore = plUsd.balanceOf(address(sPlUsd));
        uint256 bankBefore = minterReader.bankCash();

        vm.expectCall(address(dealTokenFactory), abi.encodeCall(IDealTokenFactory.syncDebt, (loanId)));
        vm.expectEmit(address(minter));
        emit MinterUpgradeable.CashRepaid(loanId, 0, 0, 50_000_000, 6_000_000, 0, _h(3));

        uint256 repaymentId = _repay(loanId, 3);

        assertEq(minterReader.bankCash(), bankBefore + 50_000_000);
        assertEq(plUsd.balanceOf(address(sPlUsd)), vaultBefore);
        assertEq(minterReader.pendingYield(), 0);
        assertEq(minterReader.pendingFees(), 6_000_000);
        assertEq(plUsd.balanceOf(address(minter)), 0);
        assertEq(sPlUsd.balanceOf(treasury), 0);
        assertEq(loanRegistry.outstanding(loanId), SENIOR_TRANCHE - 44_000_000);

        MinterUpgradeable.Repayment memory record = minterReader.repayment(loanId, repaymentId);
        assertEq(record.feeShares, 0);
        assertEq(record.fees, 6_000_000);
        assertEq(record.released, 0);
        assertFalse(record.toPocket);
        assertEq(record.feeUnlocksAt, vm.getBlockTimestamp() + FEE_DELAY);

        MinterUpgradeable.PendingFee memory fee = minterReader.pendingFee(loanId, repaymentId);
        assertEq(fee.amount, 6_000_000);
        assertEq(fee.unlocksAt, vm.getBlockTimestamp() + FEE_DELAY);
        _assertBacked();

        skip(2 * YIELD_EPOCH);
        assertEq(minter.releaseYield(), 0);
        assertEq(plUsd.balanceOf(address(sPlUsd)), vaultBefore);
        _assertBacked();
    }

    function test_repayCarvedOutLoan() public {
        uint256 loanId = _loanReadyToRepay();
        address holder = _holderOutsideVault(10_000_000, 5);
        _carveOut(loanId);

        uint256 repaymentId = _repay(loanId, 3);

        assertEq(plUsd.balanceOf(address(pocket)), SENIOR_TRANCHE);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 0);
        assertEq(minterReader.pendingFees(), 6_000_000);

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(loanId);
        assertEq(pocketData.held, SENIOR_TRANCHE - 44_000_000);
        assertEq(pocketData.releasedTotal, 44_000_000);

        MinterUpgradeable.Repayment memory record = minterReader.repayment(loanId, repaymentId);
        assertTrue(record.toPocket);
        assertEq(record.released, 44_000_000);
        assertEq(minterReader.pendingYield(), 0);
        _assertBacked();

        skip(FEE_DELAY);
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDVaultImpaired.selector);
        minter.stakeFee(loanId, repaymentId);

        vm.prank(holder);
        plUsd.transfer(address(sPlUsd), 10_000_000);
        minter.stakeFee(loanId, repaymentId);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 16_000_000);
        assertGt(sPlUsd.balanceOf(treasury), 0);
        assertEq(minterReader.pendingFees(), 0);
        _assertBacked();
    }

    function test_repayCountsAgainstBudget() public {
        uint256 loanId = _loanReadyToRepay();
        ILoanRegistry.RepaymentData memory repaymentData = _repaymentData();

        vm.prank(admin);
        minter.decreaseTxLimit(5_999_999);

        vm.prank(mintCaller);
        vm.expectRevert(RateLimiterUpgradeable.RateLimiterExceedsTxLimit.selector);
        minter.repay(loanId, repaymentData, 0, _h(3), 0);
    }

    function test_repayRejectsEquityAboveReceipts() public {
        uint256 loanId = _loanReadyToRepay();
        ILoanRegistry.RepaymentData memory repaymentData;
        repaymentData.equityDistributed = 1;

        vm.prank(mintCaller);
        vm.expectRevert(MinterUpgradeable.MinterInvalidAmount.selector);
        minter.repay(loanId, repaymentData, 0, _h(3), 0);

        repaymentData.equityDistributed = 0;
        repaymentData.offtakerReceived = 10;
        repaymentData.seniorInterest = 11;

        vm.prank(mintCaller);
        vm.expectRevert(MinterUpgradeable.MinterInvalidAmount.selector);
        minter.repay(loanId, repaymentData, 0, _h(3), 0);
    }

    function test_mintYieldCountsAgainstBudget() public {
        deal(address(usdc), yieldSource, 1_000);

        vm.prank(admin);
        minter.decreaseTxLimit(999);

        vm.prank(mintCaller);
        vm.expectRevert(RateLimiterUpgradeable.RateLimiterExceedsTxLimit.selector);
        minter.mintYield(1_000, _h(1));
    }

    function test_reverseRepay() public {
        uint256 loanId = _loanReadyToRepay();
        uint256 vaultBefore = plUsd.balanceOf(address(sPlUsd));
        uint256 sharesBefore = sPlUsd.totalSupply();
        uint256 bankBefore = minterReader.bankCash();
        uint256 repaymentId = _repay(loanId, 3);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.CashRepaymentReversed(loanId, repaymentId, 50_000_000, _h(4));

        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(4));

        assertEq(minterReader.bankCash(), bankBefore);
        assertEq(plUsd.balanceOf(address(sPlUsd)), vaultBefore);
        assertEq(sPlUsd.balanceOf(treasury), 0);
        assertEq(sPlUsd.totalSupply(), sharesBefore);
        assertEq(plUsd.balanceOf(address(minter)), 0);
        assertEq(loanRegistry.outstanding(loanId), SENIOR_TRANCHE);
        assertEq(minterReader.unabsorbedTotal(), 0);
        assertEq(minterReader.pendingFees(), 0);
        assertEq(minterReader.repayment(loanId, repaymentId).feeUnlocksAt, 0);
        assertEq(minterReader.pendingFee(loanId, repaymentId).amount, 0);
        _assertBacked();

        skip(FEE_DELAY);
        vm.expectRevert(MinterUpgradeable.MinterNoPendingFee.selector);
        minter.stakeFee(loanId, repaymentId);

        vm.prank(minterOps);
        vm.expectRevert(LoanRegistryUpgradeable.LoanRegistryRepaymentAlreadyReversed.selector);
        minter.reverseRepay(loanId, repaymentId, _h(5));

        vm.prank(minterOps);
        vm.expectRevert(LoanRegistryUpgradeable.LoanRegistryNonExistentRepayment.selector);
        minter.reverseRepay(loanId, repaymentId + 1, _h(6));
    }

    function test_reverseRepayCarvedOut() public {
        uint256 loanId = _loanReadyToRepay();
        _carveOut(loanId);
        uint256 repaymentId = _repay(loanId, 3);

        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(4));

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(loanId);
        assertEq(pocketData.held, SENIOR_TRANCHE);
        assertEq(pocketData.releasedTotal, 0);
        assertEq(plUsd.balanceOf(address(pocket)), SENIOR_TRANCHE);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 0);
        assertEq(minterReader.unabsorbedTotal(), 0);
        _assertBacked();
    }

    function test_wireOut() public {
        _wireInLp(500, 1);
        address lp = _newLp();
        deal(address(plUsd), lp, 300, true);

        vm.startPrank(lp);
        plUsd.approve(address(minter), 300);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.WireOutRequested(0, lp, 300);

        uint256 id = minter.requestWireOut(300);
        vm.stopPrank();

        assertEq(plUsd.balanceOf(lp), 0);
        assertEq(plUsd.balanceOf(address(minter)), 300);

        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterAmountMismatch.selector, 300));
        minter.settleWireOut(id, 299, 0, _h(2));

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.WireOutSettled(id, 300, 3, _h(2));

        vm.prank(minterOps);
        minter.settleWireOut(id, 300, 3, _h(2));

        assertEq(plUsd.balanceOf(address(minter)), 0);
        assertEq(minterReader.bankCash(), 200);

        MinterUpgradeable.WireOut memory wire = minterReader.wireOut(id);
        assertEq(uint8(wire.status), uint8(MinterUpgradeable.WireOutStatus.Settled));
        assertEq(wire.lp, lp);
        assertEq(wire.amount, 300);

        vm.prank(minterOps);
        vm.expectRevert(MinterUpgradeable.MinterWrongWireStatus.selector);
        minter.cancelWireOut(id);
    }

    function test_cancelWireOut() public {
        address lp = _newLp();
        deal(address(plUsd), lp, 300, true);

        vm.startPrank(lp);
        plUsd.approve(address(minter), 300);
        uint256 id = minter.requestWireOut(300);
        vm.stopPrank();

        vm.prank(whitelistAdmin);
        whitelistRegistry.disallow(lp);

        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(WhitelistAccessedUpgradeable.WhitelistAccessedNoAccess.selector, lp));
        minter.cancelWireOut(id);

        vm.prank(whitelistAdmin);
        whitelistRegistry.allow(lp);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.WireOutCancelled(id);

        vm.prank(minterOps);
        minter.cancelWireOut(id);

        assertEq(plUsd.balanceOf(lp), 300);
        assertEq(uint8(minterReader.wireOut(id).status), uint8(MinterUpgradeable.WireOutStatus.Cancelled));
    }

    function test_requestWireOutNotAllowed() public {
        address lp = makeAddr("frozenLp");
        deal(address(plUsd), lp, 300, true);

        vm.startPrank(lp);
        plUsd.approve(address(minter), 300);
        vm.expectRevert(abi.encodeWithSelector(WhitelistAccessedUpgradeable.WhitelistAccessedNoAccess.selector, lp));
        minter.requestWireOut(300);
        vm.stopPrank();
    }

    function test_usdcToBankRamp() public {
        _wireInLp(500, 1);
        _fundCustody(1_000);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.RampOpened(0, MinterUpgradeable.RampDirection.UsdcToBank, 400, _h(2));

        vm.prank(minterOps);
        uint256 id = minter.openRamp(MinterUpgradeable.RampDirection.UsdcToBank, 400, _h(2));
        assertEq(minterReader.inFlight(), 400);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.LossAbsorbed(10, 10, 0);
        vm.expectEmit(address(minter));
        emit MinterUpgradeable.CashRecorded(
            MinterUpgradeable.CashReason.Expense, 0, -10, uint64(vm.getBlockTimestamp()), _h(3)
        );
        vm.expectEmit(address(minter));
        emit MinterUpgradeable.RampClosed(id, 390, 10, _h(3));

        vm.prank(minterOps);
        minter.closeRamp(id, 390, _h(3));

        assertEq(minterReader.inFlight(), 0);
        assertEq(minterReader.bankCash(), 890);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 490);
        assertEq(minterReader.unabsorbedTotal(), 0);

        MinterUpgradeable.Ramp memory rampData = minterReader.ramp(id);
        assertTrue(rampData.closed);
        assertEq(rampData.amount, 400);
    }

    function test_usdcToBankRampNeedsCustody() public {
        _fundCustody(100);

        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterInsufficientCustody.selector, 100));
        minter.openRamp(MinterUpgradeable.RampDirection.UsdcToBank, 101, _h(2));
    }

    function test_aUsdcToBankRampCannotUseCustodyAnOpenRampAlreadyHolds() public {
        deal(address(usdc), yieldCustody, 100);

        vm.startPrank(minterOps);
        uint256 first = minter.openRamp(MinterUpgradeable.RampDirection.UsdcToBank, 100, _h(1));

        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterInsufficientCustody.selector, 100));
        minter.openRamp(MinterUpgradeable.RampDirection.UsdcToBank, 100, _h(2));

        minter.closeRamp(first, 100, _h(3));
        minter.openRamp(MinterUpgradeable.RampDirection.UsdcToBank, 100, _h(4));
        vm.stopPrank();

        assertEq(minterReader.bankCash(), 100);
        assertEq(minterReader.inFlight(), 100);
    }

    function test_setCustodiansRejectsACustodianListedTwice() public {
        address[] memory custodians = new address[](3);
        custodians[0] = yieldCustody;
        custodians[1] = makeAddr("custodianWallet");
        custodians[2] = yieldCustody;

        vm.prank(admin);
        vm.expectRevert(MinterUpgradeable.MinterSameValue.selector);
        minter.setCustodians(custodians);
    }

    function test_bankToUsdcRamp() public {
        _wireInLp(500, 1);

        vm.prank(minterOps);
        uint256 id = minter.openRamp(MinterUpgradeable.RampDirection.BankToUsdc, 400, _h(2));

        assertEq(minterReader.bankCash(), 100);
        assertEq(minterReader.inFlight(), 400);
        _assertBacked();

        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterReceivedExceedsAmount.selector, 400));
        minter.closeRamp(id, 401, _h(3));

        vm.prank(minterOps);
        minter.closeRamp(id, 400, _h(3));

        assertEq(minterReader.bankCash(), 100);
        assertEq(minterReader.inFlight(), 0);

        MinterUpgradeable.Ramp memory rampData = minterReader.ramp(id);
        assertEq(uint8(rampData.direction), uint8(MinterUpgradeable.RampDirection.BankToUsdc));
        assertTrue(rampData.closed);
        assertEq(rampData.amount, 400);

        vm.prank(minterOps);
        vm.expectRevert(MinterUpgradeable.MinterRampClosed.selector);
        minter.closeRamp(id, 400, _h(4));
    }

    function test_mintYieldMovesTheUsdcAndBooksItAsYield() public {
        deal(address(usdc), yieldSource, 1_000);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.YieldBooked(0, 700, _h(1));

        vm.prank(mintCaller);
        minter.mintYield(700, _h(1));

        assertEq(usdc.balanceOf(yieldSource), 300);
        assertEq(usdc.balanceOf(yieldCustody), 700);
        assertEq(plUsd.balanceOf(address(minter)), 700);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 0);
        assertEq(minterReader.pendingYield(), 700);
        assertEq(minterReader.bankCash(), 0);
        _assertBacked();

        vm.warp(YIELD_EPOCH + YIELD_EPOCH / 2);
        assertEq(minter.releaseYield(), 350);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 350);
        assertEq(plUsd.balanceOf(address(minter)), 350);
        _assertBacked();
    }

    function test_mintYieldNeedsTheSourcesUsdcAndApproval() public {
        deal(address(usdc), yieldSource, 100);

        vm.prank(mintCaller);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, yieldSource, 100, 101));
        minter.mintYield(101, _h(1));

        vm.prank(yieldSource);
        usdc.approve(address(minter), 50);

        vm.prank(mintCaller);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(minter), 50, 100)
        );
        minter.mintYield(100, _h(1));
        assertEq(minterReader.pendingYield(), 0);
    }

    function test_aCarvedLoansInterestGoesToTheSnapshotHolders() public {
        (address alice,) = _wireInLp(1_000 * UNIT, 1);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 2);
        _default(loanId);

        vm.startPrank(alice);
        sPlUsd.redeem(sPlUsd.balanceOf(alice), alice, alice);
        vm.stopPrank();
        (address bob,) = _wireInLp(1_000 * UNIT, 3);

        skip(YEAR);
        _recover(loanId, 500 * UNIT, 20 * UNIT, 4);
        deal(address(usdc), yieldSource, 20 * UNIT);

        vm.startPrank(mintCaller);
        minter.mintPocketInterest(loanId, 20 * UNIT, _h(5));
        vm.expectRevert(MinterUpgradeable.MinterRefHashSeen.selector);
        minter.mintPocketInterest(loanId, 20 * UNIT, _h(5));
        vm.stopPrank();

        assertEq(usdc.balanceOf(yieldSource), 0);
        assertEq(usdc.balanceOf(yieldCustody), 20 * UNIT);
        assertEq(pocket.pocket(loanId).releasedTotal, 520 * UNIT);
        assertEq(pocket.claimable(loanId, alice), 0);
        assertEq(minterReader.pendingYield(), 0);
        _assertPocketsBacked(loanId);
        _assertBacked();

        skip(FEE_DELAY);
        assertEq(minter.releaseYield(), 0);
        vm.prank(alice);
        assertEq(pocket.claim(loanId, address(0)), 520 * UNIT);
        _assertAbout(_worth(bob), 1_000 * UNIT);
        _assertPocketsBacked(loanId);
        _assertBacked();
    }

    function test_mintPocketInterestNeedsAPocketWithHolders() public {
        _holderOutsideVault(1_000 * UNIT, 1);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 2);
        deal(address(usdc), yieldSource, 1);

        vm.prank(mintCaller);
        vm.expectRevert(abi.encodeWithSelector(PocketUpgradeable.PocketNotOpened.selector, loanId));
        minter.mintPocketInterest(loanId, 1, _h(3));

        _default(loanId);

        vm.prank(mintCaller);
        vm.expectRevert(abi.encodeWithSelector(PocketUpgradeable.PocketNoHolders.selector, loanId));
        minter.mintPocketInterest(loanId, 1, _h(3));
        assertEq(usdc.balanceOf(yieldSource), 1);
    }

    function test_mintPocketInterestCountsAgainstBudget() public {
        deal(address(usdc), yieldSource, 1_000);

        vm.prank(admin);
        minter.decreaseTxLimit(999);

        vm.prank(mintCaller);
        vm.expectRevert(RateLimiterUpgradeable.RateLimiterExceedsTxLimit.selector);
        minter.mintPocketInterest(0, 1_000, _h(1));
    }

    function test_aRetriedYieldBookingLeavesNextMonthsInterestAtTheSource() public {
        (address alice,) = _wireInLp(1_000 * UNIT, 1);
        vm.warp(YIELD_EPOCH);
        deal(address(usdc), yieldSource, 200 * UNIT);

        vm.startPrank(mintCaller);
        minter.mintYield(100 * UNIT, _h(2));
        vm.expectRevert(MinterUpgradeable.MinterRefHashSeen.selector);
        minter.mintYield(100 * UNIT, _h(2));
        vm.stopPrank();

        assertEq(usdc.balanceOf(yieldSource), 100 * UNIT);
        assertEq(minterReader.pendingYield(), 100 * UNIT);

        vm.warp(3 * YIELD_EPOCH);
        minter.releaseYield();
        _assertAbout(_worth(alice), 1_100 * UNIT);
        _assertBacked();
    }

    function test_recordExpense() public {
        _wireInLp(500, 1);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.CashRecorded(MinterUpgradeable.CashReason.Expense, 0, -40, 0, _h(2));

        vm.prank(minterOps);
        minter.recordExpense(40, 0, _h(2));

        assertEq(minterReader.bankCash(), 460);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 460);
        _assertBacked();
    }

    function test_absorbBeyondVaultIsUnabsorbed() public {
        _wireInLp(100, 1);

        _mintYield(100);
        vm.warp(2 * YIELD_EPOCH);
        minter.releaseYield();

        vm.prank(minterOps);
        minter.correctVaultMint(150, _h(3));

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.LossAbsorbed(100, 50, 0);

        vm.prank(minterOps);
        minter.recordExpense(100, 0, _h(4));

        assertEq(plUsd.balanceOf(address(sPlUsd)), 0);
        assertEq(minterReader.unabsorbedTotal(), 50);
    }

    function test_recordCorrection() public {
        _escrow(100, 1);
        uint256 entryId = _disburse(_drawLoan(), 10, 2);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.CashCorrected(entryId, entryId + 1, 25, _h(3));

        vm.prank(minterOps);
        minter.recordCorrection(25, _h(3), entryId);

        assertEq(minterReader.bankCash(), 115);

        vm.prank(minterOps);
        vm.expectRevert(MinterUpgradeable.MinterRefHashSeen.selector);
        minter.recordCorrection(25, _h(3), entryId);

        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterInsufficientBankCash.selector, 116, 115));
        minter.recordCorrection(-116, _h(4), entryId);

        vm.prank(minterOps);
        vm.expectRevert(MinterUpgradeable.MinterNonExistentCashEntry.selector);
        minter.recordCorrection(1, _h(4), 99);
        assertEq(minterReader.bankCash(), 115);
    }

    function test_correctVaultMint() public {
        _wireInLp(500, 1);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.MintCorrected(120, _h(2));

        vm.prank(minterOps);
        minter.correctVaultMint(120, _h(2));

        assertEq(plUsd.balanceOf(address(sPlUsd)), 380);
        assertEq(minterReader.bankCash(), 500);
    }

    function test_usdcToBankRampCountsFailedReadAsZero() public {
        address custodianWallet = _fundCustody(300);
        vm.mockCallRevert(address(usdc), abi.encodeCall(IERC20.balanceOf, (custodianWallet)), "");

        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterInsufficientCustody.selector, 0));
        minter.openRamp(MinterUpgradeable.RampDirection.UsdcToBank, 1, _h(2));
    }

    function test_pauses() public {
        uint256 id = _escrow(500, 1);
        uint256 loanId = _drawLoan();
        ILoanRegistry.RepaymentData memory repaymentData = _repaymentData();

        vm.prank(minterOps);
        minter.pause();
        assertTrue(minter.paused());

        vm.startPrank(mintCaller);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        minter.recordWireIn(address(minter), 1, 0, _h(2));
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        minter.mintYield(1, _h(3));
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        minter.mintPocketInterest(loanId, 1, _h(5));
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        minter.repay(loanId, repaymentData, 0, _h(4), 0);
        vm.stopPrank();

        vm.startPrank(minterOps);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        minter.assignWireIn(id, minterOps);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        minter.disburse(loanId, 1, 0, _h(5));
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        minter.openRamp(MinterUpgradeable.RampDirection.BankToUsdc, 1, _h(6));
        vm.stopPrank();

        vm.prank(mintCaller);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        minter.requestWireOut(1);

        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        minter.releaseYield();

        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        minter.stakeFee(0, 0);

        vm.prank(minterOps);
        minter.returnWireIn(id, _h(7));
        assertEq(minterReader.bankCash(), 0);

        vm.prank(minterOps);
        minter.unpause();
        assertFalse(minter.paused());
    }

    function test_zeroAmountsRevert() public {
        vm.startPrank(minterOps);
        vm.expectRevert(MinterUpgradeable.MinterInvalidAmount.selector);
        minter.disburse(0, 0, 0, _h(1));
        vm.expectRevert(MinterUpgradeable.MinterInvalidAmount.selector);
        minter.openRamp(MinterUpgradeable.RampDirection.BankToUsdc, 0, _h(1));
        vm.expectRevert(MinterUpgradeable.MinterInvalidAmount.selector);
        minter.recordExpense(0, 0, _h(1));
        vm.expectRevert(MinterUpgradeable.MinterInvalidAmount.selector);
        minter.correctVaultMint(0, _h(1));
        vm.stopPrank();

        vm.prank(mintCaller);
        vm.expectRevert(MinterUpgradeable.MinterInvalidAmount.selector);
        minter.mintYield(0, _h(1));

        vm.prank(mintCaller);
        vm.expectRevert(MinterUpgradeable.MinterInvalidAmount.selector);
        minter.mintPocketInterest(0, 0, _h(1));

        vm.expectRevert(MinterUpgradeable.MinterInvalidAmount.selector);
        minter.requestWireOut(0);
    }

    function test_principalOnlyRepayment() public {
        uint256 loanId = _loanReadyToRepay();
        uint256 vaultBefore = plUsd.balanceOf(address(sPlUsd));
        uint256 windowMintBefore = minter.windowCumulativeMint();

        ILoanRegistry.RepaymentData memory repaymentData;
        repaymentData.offtakerReceived = 44_000_000;
        repaymentData.seniorPrincipalRepaid = 44_000_000;

        vm.prank(mintCaller);
        uint256 repaymentId = minter.repay(loanId, repaymentData, 0, _h(3), 0);

        assertEq(minterReader.bankCash(), 44_000_000);
        assertEq(plUsd.balanceOf(address(sPlUsd)), vaultBefore);
        assertEq(sPlUsd.balanceOf(treasury), 0);
        assertEq(minter.windowCumulativeMint(), windowMintBefore);
        assertEq(minterReader.repayment(loanId, repaymentId).feeShares, 0);
        assertEq(minterReader.repayment(loanId, repaymentId).feeUnlocksAt, 0);
        _assertBacked();

        skip(FEE_DELAY);
        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(4));

        assertEq(minterReader.bankCash(), 0);
        assertEq(plUsd.balanceOf(address(sPlUsd)), vaultBefore);
        assertEq(loanRegistry.outstanding(loanId), SENIOR_TRANCHE);
        _assertBacked();
    }

    function test_principalOnlyRecoveryOnCarvedOutLoan() public {
        uint256 loanId = _loanReadyToRepay();
        _carveOut(loanId);

        ILoanRegistry.RepaymentData memory repaymentData;
        repaymentData.offtakerReceived = 44_000_000;
        repaymentData.seniorPrincipalRepaid = 44_000_000;

        vm.prank(mintCaller);
        uint256 repaymentId = minter.repay(loanId, repaymentData, 0, _h(3), 0);

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(loanId);
        assertEq(pocketData.held, SENIOR_TRANCHE - 44_000_000);
        assertEq(pocketData.releasedTotal, 44_000_000);
        assertEq(plUsd.balanceOf(address(pocket)), SENIOR_TRANCHE);
        _assertBacked();

        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(4));

        pocketData = pocket.pocket(loanId);
        assertEq(pocketData.held, SENIOR_TRANCHE);
        assertEq(pocketData.releasedTotal, 0);
        _assertBacked();
    }

    function test_aDefaultedRecoveryCarriesTheOriginatorsShareAndPreDefaultFees() public {
        _wireInLp(1_000 * UNIT, 1);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 2);
        skip(YEAR);
        _default(loanId);
        uint256 bankBefore = minterReader.bankCash();

        ILoanRegistry.RepaymentData memory repaymentData;
        repaymentData.offtakerReceived = 340 * UNIT;
        repaymentData.seniorPrincipalRepaid = 250 * UNIT;
        repaymentData.seniorInterest = 32 * UNIT;
        repaymentData.mgmtFee = 8 * UNIT;
        repaymentData.equityDistributed = 50 * UNIT;

        vm.expectEmit(address(loanRegistry));
        emit LoanRegistryUpgradeable.PaymentRecorded(loanId, 0, repaymentData, 250 * UNIT);
        vm.expectEmit(address(minter));
        emit MinterUpgradeable.CashRepaid(loanId, 0, 0, 258 * UNIT, 8 * UNIT, 0, _h(3));

        vm.prank(mintCaller);
        uint256 repaymentId = minter.repay(loanId, repaymentData, 0, _h(3), 0);

        assertEq(minterReader.bankCash(), bankBefore + 258 * UNIT);
        assertEq(loanRegistry.outstanding(loanId), 250 * UNIT);
        assertEq(pocket.pocket(loanId).releasedTotal, 250 * UNIT);
        assertEq(minterReader.repayment(loanId, repaymentId).released, 250 * UNIT);
        assertEq(minterReader.pendingFees(), 8 * UNIT);
        _assertBacked();
    }

    function test_aLossTheVaultCannotTakeIsCoveredByThePocketsFirst() public {
        _wireInLp(100, 1);
        vm.mockCall(address(pocket), abi.encodeCall(IPocket.cover, (50)), abi.encode(uint256(30)));

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.LossAbsorbed(150, 100, 30);

        vm.prank(minterOps);
        minter.correctVaultMint(150, _h(2));

        assertEq(plUsd.balanceOf(address(sPlUsd)), 0);
        assertEq(minterReader.unabsorbedTotal(), 20);
    }

    function test_absorbRejectsCoverOverreport() public {
        _wireInLp(100, 1);
        vm.mockCall(address(pocket), abi.encodeCall(IPocket.cover, (50)), abi.encode(uint256(51)));

        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterCoveredMoreThanRequested.selector, 50, 51));
        minter.correctVaultMint(150, _h(2));
    }

    function test_aLossAfterTheCarveOutIsTakenFromThePocket() public {
        (address a,) = _wireInLp(1_000_000_000, 1);
        address b = _holderOutsideVault(1_000_000_000, 2);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 1_000_000_000, 3);
        skip(YEAR);

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);
        assertEq(sPlUsd.totalAssets(), 0);
        _assertBacked();

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(minterOps);
        minter.recordExpense(200_000_000, 0, _h(4));
        assertEq(pocket.pocket(loanId).held, 800_000_000);
        assertEq(minterReader.unabsorbedTotal(), 0);
        _assertBacked();

        vm.roll(vm.getBlockNumber() + 1);
        ILoanRegistry.RepaymentData memory recovery;
        recovery.offtakerReceived = 1_000_000_000;
        recovery.seniorPrincipalRepaid = 1_000_000_000;
        vm.prank(mintCaller);
        minter.repay(loanId, recovery, 0, _h(5), 0);

        skip(FEE_DELAY);
        vm.prank(a);
        assertEq(pocket.claim(loanId, address(0)), 800_000_000);
        assertEq(plUsd.balanceOf(b), 1_000_000_000);
        assertEq(minterReader.unabsorbedTotal(), 0);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        _assertBacked();
    }

    function test_aWriteDownBeyondItsPocketIsTakenFromTheOlderPocket() public {
        (address a,) = _wireInLp(600_000_000, 1);
        address b = _holderOutsideVault(400_000_000, 2);
        uint256 recovered = _drawLoan();
        _disburse(recovered, 500_000_000, 3);
        uint256 writtenOff = _drawLoan();
        _disburse(writtenOff, 500_000_000, 4);
        skip(YEAR);

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(recovered);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(writtenOff);
        assertEq(pocket.pocket(recovered).held, 500_000_000);
        assertEq(pocket.pocket(writtenOff).held, 100_000_000);

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(loanRegistryManager);
        loanRegistry.writeDown(writtenOff, 500_000_000);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        assertEq(pocket.pocket(recovered).held, 100_000_000);
        _assertBacked();

        vm.roll(vm.getBlockNumber() + 1);
        ILoanRegistry.RepaymentData memory recovery;
        recovery.offtakerReceived = 500_000_000;
        recovery.seniorPrincipalRepaid = 500_000_000;
        vm.prank(mintCaller);
        minter.repay(recovered, recovery, 0, _h(5), 0);

        skip(FEE_DELAY);
        vm.prank(a);
        assertEq(pocket.claim(recovered, address(0)), 100_000_000);
        assertEq(plUsd.balanceOf(b), 400_000_000);
        assertEq(minterReader.unabsorbedTotal(), 0);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        _assertBacked();
    }

    function test_aRecoveryBeforeTheWriteDownKeepsBackWhatTheYoungerPocketLacks() public {
        (address a,) = _wireInLp(600 * UNIT, 1);
        address b = _holderOutsideVault(400 * UNIT, 2);
        (uint256 recovered, uint256 writtenOff) = _twoDefaults(500 * UNIT, 500 * UNIT);
        assertEq(pocket.exposure(recovered), 400 * UNIT);

        vm.roll(300);
        _recover(recovered, 500 * UNIT, 0, 5);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(recovered);
        assertEq(pocketData.held, 0);
        assertEq(pocketData.reserved, 400 * UNIT);
        skip(FEE_DELAY);
        assertEq(pocket.claimable(recovered, a), 100 * UNIT);
        _assertBacked();

        vm.roll(301);
        vm.prank(loanRegistryManager);
        loanRegistry.writeDown(writtenOff, 500 * UNIT);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        assertEq(pocket.pocket(recovered).reserved, 0);
        vm.prank(a);
        assertEq(pocket.claim(recovered, address(0)), 100 * UNIT);
        assertEq(plUsd.balanceOf(b), 400 * UNIT);
        assertEq(minterReader.unabsorbedTotal(), 0);
        _assertBacked();

        uint256[2] memory loanIds = [recovered, writtenOff];
        for (uint256 i; i < loanIds.length; ++i) {
            vm.prank(loanRegistryManager);
            loanRegistry.closeDefaulted(loanIds[i], ILoanRegistry.ClosureReason.Default);
            pocket.settle(loanIds[i]);
        }
        assertEq(pocket.carvedOut().length, 0);
    }

    function test_aPartialRecoveryRefillsAChargeForAnotherLoanFirst() public {
        (address a,) = _wireInLp(1_000 * UNIT, 1);
        address b = _holderOutsideVault(200 * UNIT, 2);
        (uint256 older, uint256 younger) = _twoDefaults(600 * UNIT, 600 * UNIT);
        assertEq(pocket.pocket(younger).held, 400 * UNIT);

        vm.roll(300);
        vm.prank(loanRegistryManager);
        loanRegistry.writeDown(younger, 600 * UNIT);
        assertEq(pocket.pocket(older).held, 400 * UNIT);

        _recover(older, 300 * UNIT, 0, 5);
        vm.prank(loanRegistryManager);
        loanRegistry.writeDown(older, 300 * UNIT);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        skip(FEE_DELAY);
        vm.prank(a);
        assertEq(pocket.claim(older, address(0)), 100 * UNIT);
        assertEq(plUsd.balanceOf(b), 200 * UNIT);
        _assertBacked();
    }

    function test_reversingARecoveryAfterItsKeptBackPrincipalWasBurned() public {
        (address a,) = _wireInLp(600 * UNIT, 1);
        _holderOutsideVault(400 * UNIT, 2);
        (uint256 recovered, uint256 writtenOff) = _twoDefaults(500 * UNIT, 500 * UNIT);

        vm.roll(300);
        uint256 repaymentId = _recover(recovered, 500 * UNIT, 10 * UNIT, 5);
        vm.prank(loanRegistryManager);
        loanRegistry.writeDown(writtenOff, 500 * UNIT);
        vm.prank(minterOps);
        minter.reverseRepay(recovered, repaymentId, _h(6));

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(recovered);
        assertEq(pocketData.held, 100 * UNIT);
        assertEq(pocketData.reserved, 0);
        assertEq(pocketData.releasedTotal, 0);
        assertEq(loanRegistry.outstanding(recovered), 500 * UNIT);
        assertEq(DealToken(dealTokenFactory.deal(recovered).debt).balanceOf(capitalWallet), 500 * UNIT);
        assertEq(pocket.claimable(recovered, a), 0);
        _assertBacked();
    }

    function test_anExpenseAfterTheRecoveriesDoesNotDependOnWhoSettledBefore() public {
        uint256 snapshot = vm.snapshotState();
        (uint256 claimed, uint256 unabsorbed) = _expenseAndRecoveries(false, true);
        vm.revertToState(snapshot);
        (uint256 claimedUnsettled, uint256 unabsorbedUnsettled) = _expenseAndRecoveries(false, false);

        assertEq(claimedUnsettled, claimed);
        assertEq(unabsorbedUnsettled, unabsorbed);
        assertEq(claimed, 80 * UNIT);
        assertEq(unabsorbed, 20 * UNIT);
    }

    function test_aWriteDownDoesNotDependOnWhoSettledBefore() public {
        uint256 snapshot = vm.snapshotState();
        (uint256 paid, uint256 claimed) = _writeDownAfterARecovery(true);
        vm.revertToState(snapshot);
        (uint256 paidUnsettled, uint256 claimedUnsettled) = _writeDownAfterARecovery(false);

        assertEq(paidUnsettled, paid);
        assertEq(claimedUnsettled, claimed);
        assertEq(paid, 25 * UNIT);
        assertEq(claimed, 275 * UNIT);
    }

    function test_aNewDefaultDoesNotDependOnWhoSettledBefore() public {
        uint256 snapshot = vm.snapshotState();
        (uint256 claimed, uint256 unabsorbed) = _defaultAfterRecoveries(true);
        vm.revertToState(snapshot);
        (uint256 claimedUnsettled, uint256 unabsorbedUnsettled) = _defaultAfterRecoveries(false);

        assertEq(claimedUnsettled, claimed);
        assertEq(unabsorbedUnsettled, unabsorbed);
        assertEq(claimed, 600 * UNIT);
        assertEq(unabsorbed, 500 * UNIT);
    }

    function test_anExpenseBeforeTheRecoveriesIsTakenFromTheStakers() public {
        (uint256 claimed, uint256 unabsorbed) = _expenseAndRecoveries(true, false);
        assertEq(unabsorbed, 0);
        _assertAbout(claimed, 60 * UNIT);
    }

    function test_absorbRejectsOverreport() public {
        _wireInLp(500, 1);
        vm.mockCall(address(sPlUsd), abi.encodeCall(IStakedPipelineUSD.pull, (40)), abi.encode(uint256(41)));

        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(MinterUpgradeable.MinterPulledMoreThanRequested.selector, 40, 41));
        minter.recordExpense(40, 0, _h(2));
    }

    function test_viewsRevertForUnknownRecords() public {
        vm.expectRevert(MinterUpgradeable.MinterNonExistentWireIn.selector);
        minterReader.wireIn(0);
        vm.expectRevert(MinterUpgradeable.MinterNonExistentWireOut.selector);
        minterReader.wireOut(0);
        vm.expectRevert(MinterUpgradeable.MinterNonExistentRamp.selector);
        minterReader.ramp(0);
        vm.expectRevert(MinterUpgradeable.MinterNonExistentCashEntry.selector);
        minterReader.disbursement(0);
    }

    function test_yieldBookedInAnEpochVestsOverTheNext() public {
        vm.warp(5 days);
        _mintYield(300);
        vm.warp(20 days);
        _mintYield(600);
        vm.warp(YIELD_EPOCH - 1);
        assertEq(minter.releaseYield(), 0);
        assertEq(minterReader.pendingYield(), 900);

        vm.warp(40 days);
        assertEq(minterReader.releasableYield(), 300);
        _mintYield(900);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 300);

        vm.warp(45 days);
        vm.expectEmit(address(minter));
        emit MinterUpgradeable.YieldReleased(150);
        assertEq(minter.releaseYield(), 150);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 450);

        YieldVesting.Schedule memory schedule = minterReader.yieldSchedule();
        assertEq(schedule.epoch, 1);
        assertEq(schedule.accruing, 900);
        assertEq(schedule.vesting, 900);
        assertEq(schedule.released, 450);

        vm.warp(75 days);
        minter.releaseYield();
        assertEq(plUsd.balanceOf(address(sPlUsd)), 1_350);

        vm.warp(90 days);
        minter.releaseYield();
        assertEq(plUsd.balanceOf(address(sPlUsd)), 1_800);
        assertEq(minterReader.pendingYield(), 0);
        assertEq(usdc.balanceOf(yieldCustody), 1_800);
        _assertBacked();
    }

    function test_releaseYieldCatchesUpAfterAGap() public {
        _mintYield(300);
        vm.warp(YIELD_EPOCH + 1 days);
        _mintYield(600);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 10);

        vm.warp(3 * YIELD_EPOCH);
        assertEq(minterReader.releasableYield(), 890);
        assertEq(minter.releaseYield(), 890);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 900);
        assertEq(minter.releaseYield(), 0);
    }

    function test_readerAgreesWithReleases() public {
        _mintYield(1_000);
        uint256[5] memory times = [
            YIELD_EPOCH + 1, YIELD_EPOCH + 7 days, 2 * YIELD_EPOCH + 3 days, 2 * YIELD_EPOCH + 9 days, 5 * YIELD_EPOCH
        ];

        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            if (i == 2) _mintYield(777);

            uint256 pending = minterReader.pendingYield();
            uint256 releasable = minterReader.releasableYield();
            YieldVesting.Schedule memory expected = minterReader.yieldSchedule();

            assertEq(minter.releaseYield(), releasable);
            assertEq(minterReader.releasableYield(), 0);
            assertEq(minterReader.pendingYield(), pending - releasable);

            YieldVesting.Schedule memory stored = minterReader.yieldSchedule();
            assertEq(stored.epoch, expected.epoch);
            assertEq(stored.accruing, expected.accruing);
            assertEq(stored.vesting, expected.vesting);
            assertEq(stored.released, expected.released);
        }

        assertEq(plUsd.balanceOf(address(sPlUsd)), 1_777);
        assertEq(minterReader.pendingYield(), 0);
    }

    function test_newSharesArePricedAfterTheVestedYield() public {
        (address first,) = _wireInLp(1_000, 1);
        _mintYield(1_000);

        vm.warp(YIELD_EPOCH + YIELD_EPOCH / 2);
        (address second,) = _wireInLp(1_500, 3);

        assertEq(sPlUsd.balanceOf(first), 1_000 * SHARE_UNIT);
        assertEq(sPlUsd.balanceOf(second), Math.mulDiv(1_500, 1_000 * SHARE_UNIT + SHARE_UNIT, 1_500 + 1));
        assertEq(plUsd.balanceOf(address(sPlUsd)), 3_000);
        assertEq(minterReader.releasableYield(), 0);
    }

    function test_stakeFeeWaitsForTheDelayThenStakesForTheTreasury() public {
        uint256 loanId = _loanReadyToRepay();
        uint256 repaymentId = _repay(loanId, 3);

        skip(FEE_DELAY - 1);
        vm.expectRevert(MinterUpgradeable.MinterFeeLocked.selector);
        minter.stakeFee(loanId, repaymentId);

        skip(1);
        uint256 vaultBefore = plUsd.balanceOf(address(sPlUsd)) + minterReader.releasableYield();
        uint256 expectedShares = Math.mulDiv(6_000_000, sPlUsd.totalSupply() + SHARE_UNIT, vaultBefore + 1);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.FeeStaked(loanId, repaymentId, 6_000_000, expectedShares);
        assertEq(minter.stakeFee(loanId, repaymentId), expectedShares);

        assertEq(plUsd.balanceOf(address(sPlUsd)), vaultBefore + 6_000_000);
        assertEq(sPlUsd.balanceOf(treasury), expectedShares);
        assertEq(minterReader.repayment(loanId, repaymentId).feeShares, expectedShares);
        assertEq(minterReader.pendingFee(loanId, repaymentId).amount, 0);
        assertEq(minterReader.pendingFees(), 0);
        assertEq(plUsd.balanceOf(address(minter)), 0);
        _assertBacked();

        vm.expectRevert(MinterUpgradeable.MinterNoPendingFee.selector);
        minter.stakeFee(loanId, repaymentId);
    }

    function test_stakeFeeIsPricedAfterTheVestedYield() public {
        uint256 loanId = _loanReadyToRepay();
        uint256 repaymentId = _repay(loanId, 3);
        _mintYield(50_000_000);
        assertEq(sPlUsd.balanceOf(treasury), 0);

        skip(30 days);
        uint256 vested = minterReader.releasableYield();
        assertGt(vested, 0);
        uint256 expectedShares =
            Math.mulDiv(6_000_000, sPlUsd.totalSupply() + SHARE_UNIT, plUsd.balanceOf(address(sPlUsd)) + vested + 1);

        uint256 shares = minter.stakeFee(loanId, repaymentId);

        assertEq(shares, expectedShares);
        assertLt(shares, 6_000_000 * SHARE_UNIT);
        assertEq(sPlUsd.balanceOf(treasury), shares);
        assertEq(minterReader.repayment(loanId, repaymentId).feeShares, shares);
        assertEq(plUsd.balanceOf(address(minter)), minterReader.pendingYield());
    }

    function test_aRepaymentWithAFeeIsReversibleAfterTheFeeDelayLikeOneWithout() public {
        uint256 loanId = _loanReadyToRepay();
        uint256 supplyBefore = plUsd.totalSupply();
        uint256 bankBefore = minterReader.bankCash();
        uint256 withFee = _repay(loanId, 3);
        uint256 noFee = _recover(loanId, 44_000_000, 1_000_000, 4);

        skip(FEE_DELAY);
        vm.startPrank(minterOps);
        minter.reverseRepay(loanId, withFee, _h(5));
        minter.reverseRepay(loanId, noFee, _h(6));
        vm.stopPrank();

        assertEq(loanRegistry.outstanding(loanId), SENIOR_TRANCHE);
        assertEq(minterReader.bankCash(), bankBefore);
        assertEq(minterReader.pendingFees(), 0);
        assertEq(plUsd.totalSupply(), supplyBefore);
        _assertBacked();

        vm.expectRevert(MinterUpgradeable.MinterNoPendingFee.selector);
        minter.stakeFee(loanId, withFee);
    }

    function test_aLateReversalLeavesTheStakedFeeToAVaultMintCorrection() public {
        uint256 loanId = _loanReadyToRepay();
        uint256 bankBefore = minterReader.bankCash();
        uint256 repaymentId = _repay(loanId, 3);

        skip(FEE_DELAY);
        uint256 shares = minter.stakeFee(loanId, repaymentId);

        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(4));

        assertEq(loanRegistry.outstanding(loanId), SENIOR_TRANCHE);
        assertEq(minterReader.bankCash(), bankBefore);
        assertEq(sPlUsd.balanceOf(treasury), shares);
        assertEq(plUsd.totalSupply(), _minterAssets() + 6_000_000);

        vm.prank(minterOps);
        minter.correctVaultMint(6_000_000, _h(5));

        _assertBacked();
    }

    function test_aReversedFeeNeverReachesADefaultSnapshot() public {
        (address lp,) = _wireInLp(1_000_000_000, 1);
        uint256 paying = _drawLoan();
        _disburse(paying, 300_000_000, 2);
        uint256 defaulting = _drawLoan();
        _disburse(defaulting, 500_000_000, 3);
        skip(YEAR);

        ILoanRegistry.RepaymentData memory repaymentData;
        repaymentData.offtakerReceived = 25_000_000;
        repaymentData.seniorInterest = 20_000_000;
        repaymentData.mgmtFee = 5_000_000;
        vm.prank(mintCaller);
        uint256 repaymentId = minter.repay(paying, repaymentData, 0, _h(4), 0);
        assertEq(sPlUsd.balanceOf(treasury), 0);
        _assertBacked();

        vm.roll(vm.getBlockNumber() + 1);
        uint256 snapshotBlock = vm.getBlockNumber();
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(defaulting);
        assertEq(pocket.pocket(defaulting).supplyAtSnapshot, sPlUsd.balanceOf(lp));
        assertEq(sPlUsd.balanceAt(treasury, snapshotBlock), 0);
        _assertBacked();

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(minterOps);
        minter.reverseRepay(paying, repaymentId, _h(5));
        assertEq(minterReader.pendingFees(), 0);
        assertEq(sPlUsd.totalAssets(), 500_000_000);
        _assertBacked();

        vm.roll(vm.getBlockNumber() + 1);
        ILoanRegistry.RepaymentData memory recovery;
        recovery.offtakerReceived = 500_000_000;
        recovery.seniorPrincipalRepaid = 500_000_000;
        vm.prank(mintCaller);
        minter.repay(defaulting, recovery, 0, _h(6), 0);

        skip(FEE_DELAY);
        assertEq(pocket.claimable(defaulting, treasury), 0);
        vm.prank(lp);
        assertEq(pocket.claim(defaulting, address(0)), 500_000_000);
        assertEq(sPlUsd.previewRedeem(sPlUsd.balanceOf(lp)), 500_000_000);
        _assertBacked();
    }

    function test_aReversedRepaymentLeavesTheFullInterestBookable() public {
        _wireInLp(1_000_000_000, 1);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 400_000_000, 2);
        uint256 control = _drawLoan();
        _disburse(control, 400_000_000, 3);
        uint256 start = vm.getBlockTimestamp();
        uint256 month = YEAR / 12;

        vm.warp(start + month);
        uint256 month1 = loanRegistry.loanMoney(control).accruedInterest;
        _repayInterest(loanId, month1, 4);
        _repayInterest(control, month1, 5);

        vm.warp(start + month + 10 days);
        ILoanRegistry.RepaymentData memory principal;
        principal.offtakerReceived = 200_000_000;
        principal.seniorPrincipalRepaid = 200_000_000;
        vm.prank(mintCaller);
        uint256 principalId = minter.repay(loanId, principal, 0, _h(6), 0);

        vm.warp(start + month + 13 days);
        vm.prank(minterOps);
        minter.reverseRepay(loanId, principalId, _h(7));

        vm.warp(start + 2 * month);
        uint256 month2 = loanRegistry.loanMoney(control).accruedInterest;
        _repayInterest(loanId, month2, 8);
        _repayInterest(control, month2, 9);

        assertEq(loanRegistry.outstanding(loanId), loanRegistry.outstanding(control));
        _assertBacked();
    }

    function test_repayACarvedOutLoanWhosePocketHasNoHoldersLeavesThePocketAlone() public {
        uint256 loanId = _loanReadyToRepay();
        _carveOut(loanId);
        vm.mockCall(address(pocket), abi.encodeCall(IPocket.hasHolders, (loanId)), abi.encode(false));
        uint256 vaultBefore = plUsd.balanceOf(address(sPlUsd));
        uint256 pocketBefore = plUsd.balanceOf(address(pocket));

        uint256 repaymentId = _repayWithoutFees(loanId, 3);

        assertEq(pocket.pocket(loanId).releasedTotal, 0);
        assertEq(plUsd.balanceOf(address(pocket)), pocketBefore);
        assertEq(minterReader.pendingYield(), 0);
        MinterUpgradeable.Repayment memory record = minterReader.repayment(loanId, repaymentId);
        assertFalse(record.toPocket);
        assertEq(plUsd.balanceOf(address(sPlUsd)), vaultBefore);
    }

    function test_reverseRepayOfAPocketWithoutHoldersLeavesThePocketAlone() public {
        uint256 loanId = _loanReadyToRepay();
        _carveOut(loanId);
        vm.mockCall(address(pocket), abi.encodeCall(IPocket.hasHolders, (loanId)), abi.encode(false));
        uint256 repaymentId = _repayWithoutFees(loanId, 3);

        vm.expectCall(address(pocket), abi.encodeWithSelector(IPocket.unrelease.selector), 0);
        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(4));

        assertEq(minterReader.pendingYield(), 0);
        assertEq(plUsd.balanceOf(address(minter)), 0);
        assertEq(minterReader.unabsorbedTotal(), 0);
    }

    function test_aLoanWhosePocketHasNoHoldersIsRepaidLikeALiveLoan() public {
        address a = _holderOutsideVault(1_000_000_000, 1);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 1_000_000_000, 2);
        assertEq(sPlUsd.totalSupply(), 0);
        skip(YEAR);

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(loanId);
        assertEq(pocketData.supplyAtSnapshot, 0);
        assertEq(pocketData.held, 0);
        assertFalse(pocket.hasHolders(loanId));
        _assertBacked();

        vm.roll(vm.getBlockNumber() + 1);
        uint256 repaymentId = _recover(loanId, 1_000_000_000, 10_000_000, 3);
        assertFalse(minterReader.repayment(loanId, repaymentId).toPocket);
        assertEq(pocket.pocket(loanId).releasedTotal, 0);
        assertEq(plUsd.balanceOf(address(pocket)), 0);
        assertEq(pocket.claimable(loanId, a), 0);
        assertEq(minterReader.pendingYield(), 0);
        assertEq(loanRegistry.outstanding(loanId), 0);
        _assertBacked();
    }

    function test_yieldVestedIntoAVaultWithNoSharesGoesToTheNextStaker() public {
        _holderOutsideVault(1_000_000_000, 1);
        _mintYield(10_000_000);

        skip(2 * YIELD_EPOCH);
        assertEq(minter.releaseYield(), 10_000_000);
        assertEq(sPlUsd.totalSupply(), 0);
        assertEq(sPlUsd.totalAssets(), 10_000_000);

        (address b,) = _wireInLp(1_000_000_000, 4);
        (address c,) = _wireInLp(5_000_000, 5);

        uint256 worthB = sPlUsd.previewRedeem(sPlUsd.balanceOf(b));
        uint256 worthC = sPlUsd.previewRedeem(sPlUsd.balanceOf(c));
        assertLe(worthB, 1_010_000_000);
        assertGe(worthB, 1_010_000_000 - 1);
        assertLe(worthC, 5_000_000);
        assertGe(worthC, 5_000_000 - 1);
        _assertBacked();
    }

    function test_aRepaymentReversedAfterTheDefaultIsChargedToTheVault() public {
        (address a,) = _wireInLp(1_000 * UNIT, 1);
        address b = _holderOutsideVault(1_000 * UNIT, 2);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 3);
        uint256 repaymentId = _recover(loanId, 200 * UNIT, 0, 4);
        _default(loanId);

        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(5));
        uint256 pocketId = pocket.reversalPockets(loanId)[0].pocketId;
        assertEq(pocket.pocket(loanId).held, 300 * UNIT);
        assertEq(pocket.pocket(pocketId).held, 200 * UNIT);
        _assertBacked();

        _writeDown(loanId, 500 * UNIT);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        _assertAbout(_worth(a), 500 * UNIT);
        assertEq(plUsd.balanceOf(b), 1_000 * UNIT);
        _assertBacked();
    }

    function test_aRepaymentReversedAfterTheDefaultIsRecoveredByWhoeverPaidForIt() public {
        (address a,) = _wireInLp(1_000 * UNIT, 1);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 3);
        uint256 repaymentId = _recover(loanId, 200 * UNIT, 0, 4);
        _default(loanId);

        vm.startPrank(a);
        sPlUsd.redeem(sPlUsd.balanceOf(a), a, a);
        vm.stopPrank();
        (address b,) = _wireInLp(400 * UNIT, 2);

        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(5));
        uint256 pocketId = pocket.reversalPockets(loanId)[0].pocketId;

        vm.roll(vm.getBlockNumber() + 1);
        _recover(loanId, 200 * UNIT, 0, 6);
        skip(FEE_DELAY);
        assertEq(pocket.claimable(loanId, a), 0);
        vm.prank(b);
        assertEq(pocket.claim(pocketId, address(0)), 200 * UNIT);

        _recover(loanId, 300 * UNIT, 0, 7);
        skip(FEE_DELAY);
        vm.prank(a);
        assertEq(pocket.claim(loanId, address(0)), 300 * UNIT);
        _assertAbout(_worth(b), 200 * UNIT);
        _assertBacked();
    }

    function test_theWholePrincipalReversedAfterADefaultOnInterestIsCovered() public {
        (address a,) = _wireInLp(1_000 * UNIT, 1);
        address b = _holderOutsideVault(1_000 * UNIT, 2);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 3);
        skip(YEAR);
        uint256 repaymentId = _recover(loanId, 500 * UNIT, 0, 4);
        _default(loanId);
        assertEq(pocket.pocket(loanId).held, 0);

        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(5));
        _writeDown(loanId, 500 * UNIT);

        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        _assertAbout(_worth(a), 500 * UNIT);
        assertEq(plUsd.balanceOf(b), 1_000 * UNIT);
        _assertBacked();
    }

    function test_aRepaymentBookedWithNoHoldersAndReversedAfterARedefaultIsCovered() public {
        _holderOutsideVault(1_000 * UNIT, 1);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 2);
        _default(loanId);
        uint256 repaymentId = _recover(loanId, 200 * UNIT, 0, 3);

        vm.prank(loanRegistryManager);
        loanRegistry.cure(loanId);
        (address a,) = _wireInLp(1_000 * UNIT, 4);
        _default(loanId);
        assertEq(pocket.pocket(loanId).held, 300 * UNIT);

        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(5));
        _writeDown(loanId, 500 * UNIT);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        _assertAbout(_worth(a), 500 * UNIT);
        _assertBacked();
    }

    function test_aReversedGapFillingRecoveryIsTakenBackFromALaterRelease() public {
        (address a,) = _wireInLp(300 * UNIT, 1);
        address b = _holderOutsideVault(200 * UNIT, 2);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 3);
        _default(loanId);
        assertEq(pocket.pocket(loanId).held, 300 * UNIT);

        uint256 repaymentId = _recover(loanId, 150 * UNIT, 0, 4);
        _recover(loanId, 200 * UNIT, 0, 5);
        assertEq(pocket.pocket(loanId).releasedTotal, 150 * UNIT);

        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(6));
        assertEq(pocket.pocket(loanId).held, 300 * UNIT);
        skip(FEE_DELAY);
        assertEq(pocket.claimable(loanId, a), 0);

        _writeDown(loanId, 300 * UNIT);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        assertEq(plUsd.balanceOf(b), 200 * UNIT);
        _assertBacked();
    }

    function test_aRecoveryFillsWhatTheVaultCouldNotFundFirst() public {
        _wireInLp(300 * UNIT, 1);
        address b = _holderOutsideVault(700 * UNIT, 2);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 3);
        uint256 repaymentId = _recover(loanId, 300 * UNIT, 0, 4);
        _default(loanId);
        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(5));
        uint256 pocketId = pocket.reversalPockets(loanId)[0].pocketId;
        assertEq(pocket.pocket(loanId).held, 200 * UNIT);
        assertEq(pocket.pocket(pocketId).held, 100 * UNIT);

        _recover(loanId, 100 * UNIT, 0, 6);
        assertEq(pocket.pocket(pocketId).held, 100 * UNIT);
        assertEq(pocket.pocket(pocketId).releasedTotal, 0);

        _writeDown(loanId, 400 * UNIT);
        assertEq(loanRegistryReader.unabsorbedTotal(), 100 * UNIT);
        assertEq(plUsd.balanceOf(b), 700 * UNIT);
    }

    function testFuzz_reversedRepaymentsEndAsIfNeverBooked(
        uint256 staked,
        uint256 outside,
        uint256[5] memory principals,
        uint8 reversed,
        bool lateFirst
    ) public {
        staked = bound(staked, 1 * UNIT, 1_000 * UNIT);
        outside = bound(outside, 0, 1_000 * UNIT);
        uint256 disbursed = Math.min(staked + outside, 1_000 * UNIT);
        uint256 left = disbursed;
        for (uint256 i; i < principals.length; ++i) {
            principals[i] = bound(principals[i], 0, left);
            left -= principals[i];
        }

        uint256 snapshot = vm.snapshotState();
        (uint256 paid, uint256 unabsorbed) = _bounces(staked, outside, disbursed, principals, reversed, true, lateFirst);
        vm.revertToState(snapshot);
        (uint256 paidControl, uint256 unabsorbedControl) =
            _bounces(staked, outside, disbursed, principals, reversed, false, lateFirst);

        assertEq(unabsorbed, unabsorbedControl);
        assertApproxEqAbs(paid, paidControl, 5);
    }

    function test_aClaimDoesNotBlockReversingALaterRecovery() public {
        (address a,) = _wireInLp(1_000 * UNIT, 1);
        address b = _holderOutsideVault(1_000 * UNIT, 2);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 3);
        _default(loanId);

        _recover(loanId, 100 * UNIT, 0, 4);
        skip(FEE_DELAY);
        vm.prank(a);
        assertEq(pocket.claim(loanId, address(0)), 100 * UNIT);

        uint256 repaymentId = _recover(loanId, 50 * UNIT, 0, 5);
        vm.prank(a);
        assertEq(pocket.claim(loanId, address(0)), 0);
        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(6));
        assertEq(loanRegistry.outstanding(loanId), 400 * UNIT);
        assertEq(pocket.pocket(loanId).held, 400 * UNIT);

        _writeDown(loanId, 400 * UNIT);
        skip(FEE_DELAY);
        assertEq(pocket.claimable(loanId, a), 0);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        assertEq(plUsd.balanceOf(b), 1_000 * UNIT);
        _assertBacked();
    }

    function test_aRecoveryIsReversibleUntilItUnlocks() public {
        (address a,) = _wireInLp(1_000 * UNIT, 1);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 2);
        _default(loanId);
        uint256 repaymentId = _recover(loanId, 200 * UNIT, 0, 3);

        uint256 snapshot = vm.snapshotState();
        skip(FEE_DELAY - 1);
        assertEq(pocket.claimable(loanId, a), 0);
        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(4));
        assertEq(pocket.pocket(loanId).held, 500 * UNIT);

        vm.revertToState(snapshot);
        skip(FEE_DELAY);
        assertEq(pocket.claimable(loanId, a), 200 * UNIT);
        vm.prank(minterOps);
        vm.expectRevert(abi.encodeWithSelector(PocketUpgradeable.PocketExceedsReversible.selector, loanId));
        minter.reverseRepay(loanId, repaymentId, _h(4));
    }

    function testFuzz_repaymentsReversedInAnyOrderEndAsIfNeverBooked(
        uint256 staked,
        uint256 outside,
        uint256[6] memory principals,
        uint256[6] memory gaps,
        uint256[6] memory delays,
        uint8 reversed
    ) public {
        staked = bound(staked, 1 * UNIT, 1_000 * UNIT);
        outside = bound(outside, 0, 1_000 * UNIT);
        uint256 disbursed = Math.min(staked + outside, 1_000 * UNIT);
        uint256 left = disbursed;
        for (uint256 i; i < principals.length; ++i) {
            principals[i] = bound(principals[i], 0, left);
            left -= principals[i];
            gaps[i] = i < 2 ? 0 : bound(gaps[i], 0, 8);
            delays[i] = bound(delays[i], 1, 13);
        }

        uint256 snapshot = vm.snapshotState();
        (uint256 paid, uint256 unabsorbed) =
            _bouncesOverTime([staked, outside, disbursed], principals, gaps, delays, reversed, true);
        vm.revertToState(snapshot);
        (uint256 paidControl, uint256 unabsorbedControl) =
            _bouncesOverTime([staked, outside, disbursed], principals, gaps, delays, reversed, false);

        assertEq(unabsorbed, unabsorbedControl);
        assertApproxEqAbs(paid, paidControl, 5);
    }

    function test_reversingARecoveryForAPocketWithNoHoldersRestoresTheLoan() public {
        _holderOutsideVault(1_000_000_000, 1);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 1_000_000_000, 2);
        skip(YEAR);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);

        uint256 repaymentId = _recover(loanId, 200_000_000, 10_000_000, 3);
        vm.prank(minterOps);
        minter.reverseRepay(loanId, repaymentId, _h(4));

        assertEq(minterReader.pendingYield(), 0);
        assertEq(pocket.pocket(loanId).releasedTotal, 0);
        assertEq(loanRegistry.outstanding(loanId), 1_000_000_000);
        assertEq(minterReader.unabsorbedTotal(), 0);
        _assertBacked();
    }

    function test_aCuredLoanWithNoHoldersIsCarvedOutOnRedefault() public {
        _holderOutsideVault(1_000_000_000, 1);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 1_000_000_000, 2);
        skip(YEAR);

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);
        assertFalse(pocket.hasHolders(loanId));
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(loanRegistryManager);
        loanRegistry.cure(loanId);

        (address b,) = _wireInLp(1_000_000_000, 3);
        ILoanRegistry.RepaymentData memory repaymentData;
        repaymentData.offtakerReceived = 50_000_000;
        repaymentData.seniorInterest = 50_000_000;
        vm.prank(mintCaller);
        uint256 repaymentId = minter.repay(loanId, repaymentData, 0, _h(4), 0);
        assertFalse(minterReader.repayment(loanId, repaymentId).toPocket);
        assertEq(minterReader.pendingYield(), 0);

        vm.roll(vm.getBlockNumber() + 1);
        uint256 snapshotBlock = vm.getBlockNumber();
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(loanId);
        assertEq(pocketData.snapshotBlock, snapshotBlock);
        assertEq(pocketData.supplyAtSnapshot, sPlUsd.balanceOf(b));
        assertEq(pocketData.held, 1_000_000_000);
        assertEq(sPlUsd.totalAssets(), 0);
        _assertBacked();

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(loanRegistryManager);
        loanRegistry.writeDown(loanId, 1_000_000_000);
        assertEq(pocket.pocket(loanId).burnedTotal, 1_000_000_000);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        assertEq(minterReader.unabsorbedTotal(), 0);
        _assertBacked();
    }

    function test_aLossTheHeldYieldCoversLeavesTheVaultAlone() public {
        _stakedWithHeldYield();
        vm.warp(YIELD_EPOCH + 3 days);
        _expense(100, 3);

        assertEq(plUsd.balanceOf(address(sPlUsd)), 1_030);
        assertEq(minterReader.pendingYield(), 170);
        assertEq(minterReader.unabsorbedTotal(), 0);
        _assertSchedule(1, 0, 188, 18);

        vm.warp(YIELD_EPOCH + 33 days / 2);
        assertEq(minter.releaseYield(), 85);
        vm.warp(2 * YIELD_EPOCH);
        assertEq(minter.releaseYield(), 85);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 1_200);
        _assertBacked();
    }

    function test_aLossBeyondTheHeldYieldTakesTheRestFromTheVault() public {
        _stakedWithHeldYield();
        vm.warp(YIELD_EPOCH + 3 days);
        vm.prank(minterOps);
        minter.correctVaultMint(1_200, _h(3));

        assertEq(plUsd.balanceOf(address(sPlUsd)), 100);
        assertEq(minterReader.unabsorbedTotal(), 0);
        assertEq(minterReader.pendingYield(), 0);
        _assertSchedule(1, 0, 0, 0);

        vm.warp(3 * YIELD_EPOCH);
        assertEq(minter.releaseYield(), 0);
    }

    function test_aLossBeyondTheVaultAndItsYieldFallsToThePocketsThenUnabsorbed() public {
        _stakedWithHeldYield();
        vm.mockCall(address(pocket), abi.encodeCall(IPocket.cover, (100)), abi.encode(uint256(30)));

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.LossAbsorbed(1_400, 1_300, 30);

        vm.prank(minterOps);
        minter.correctVaultMint(1_400, _h(3));

        assertEq(plUsd.balanceOf(address(sPlUsd)), 0);
        assertEq(minterReader.pendingYield(), 0);
        assertEq(minterReader.unabsorbedTotal(), 70);
    }

    function test_aLossShrinksEveryBookingHeldByTheSameShare() public {
        _stakedWithHeldYield();
        vm.warp(YIELD_EPOCH + 3 days);
        _mintYield(100);
        _expense(185, 4);

        _assertSchedule(1, 50, 150, 15);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 1_030);

        vm.warp(2 * YIELD_EPOCH);
        assertEq(minter.releaseYield(), 135);
        vm.warp(3 * YIELD_EPOCH);
        assertEq(minter.releaseYield(), 50);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 1_215);
        _assertBacked();
    }

    function test_releaseForCarveOutReleasesTheCarveOutsShareOfTheHeldYield() public {
        _stakedWithHeldYield();
        vm.warp(YIELD_EPOCH + YIELD_EPOCH / 2);

        vm.prank(address(loanRegistry));
        vm.expectRevert(
            abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, address(loanRegistry))
        );
        minter.releaseForCarveOut(920);

        vm.expectEmit(address(minter));
        emit MinterUpgradeable.YieldReleased(270);

        vm.prank(address(sPlUsd));
        assertEq(minter.releaseForCarveOut(920), 270);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 1_270);
        assertEq(minterReader.pendingYield(), 30);

        vm.prank(minterOps);
        minter.pause();

        vm.prank(address(sPlUsd));
        assertEq(minter.releaseForCarveOut(1_270), 30);
        assertEq(plUsd.balanceOf(address(sPlUsd)), 1_300);
        assertEq(minterReader.pendingYield(), 0);
        _assertBacked();
    }

    function test_aDefaultTakesItsShareOfTheVaultOfTheHeldYield() public {
        uint256[5][4] memory cases = [
            [uint256(920), 920, 350, 30, 0],
            [uint256(1_150), 1_150, 150, 0, 0],
            [uint256(1_200), 1_200, 100, 0, 0],
            [uint256(1_500), 1_300, 0, 0, 200]
        ];

        for (uint256 i; i < cases.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            uint256 loan = cases[i][0] * UNIT;
            (address a,, uint256 loanId) = _stakedWithHeldYield(loan);
            _midEpoch1(200);

            vm.prank(loanRegistryManager);
            loanRegistry.setDefault(loanId);
            assertEq(pocket.pocket(loanId).held, cases[i][1] * UNIT);
            assertEq(sPlUsd.totalAssets(), cases[i][2] * UNIT);
            assertEq(minterReader.pendingYield(), cases[i][3] * UNIT);
            _assertBacked();

            vm.roll(201);
            vm.prank(loanRegistryManager);
            loanRegistry.writeDown(loanId, loan);
            assertEq(loanRegistryReader.unabsorbedTotal(), cases[i][4] * UNIT);

            vm.warp(2 * YIELD_EPOCH + 1);
            minter.releaseYield();
            _assertAbout(_worth(a), (cases[i][2] + cases[i][3]) * UNIT);
            vm.revertToState(snapshot);
        }
    }

    function test_aStakeAfterADefaultTakesNoPartOfTheHeldYield() public {
        (address a,, uint256 loanId) = _stakedWithHeldYield(1_200 * UNIT);
        _midEpoch1(200);
        minter.releaseYield();

        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);
        assertEq(sPlUsd.totalAssets(), 100 * UNIT);
        assertEq(minterReader.pendingYield(), 0);

        vm.roll(201);
        (address c,) = _wireInLp(UNIT, 5);
        vm.warp(2 * YIELD_EPOCH + 1);
        minter.releaseYield();

        _assertAbout(_worth(c), UNIT);
        _assertAbout(_worth(a), 100 * UNIT);
        _assertBacked();
    }

    function test_aGiftToTheVaultBeforeADefaultDoesNotPay() public {
        (address a,, uint256 loanId) = _stakedWithHeldYield(1_160 * UNIT);
        address m = _holderOutsideVault(111 * UNIT, 5);
        _midEpoch1(200);

        vm.prank(m);
        plUsd.transfer(address(sPlUsd), 11 * UNIT);
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);
        assertEq(pocket.pocket(loanId).held, 1_160 * UNIT);

        vm.roll(201);
        vm.startPrank(m);
        plUsd.approve(address(sPlUsd), 100 * UNIT);
        sPlUsd.deposit(100 * UNIT, m);
        vm.stopPrank();
        vm.warp(2 * YIELD_EPOCH + 1);
        minter.releaseYield();

        assertLt(_worth(m) + 10 * UNIT, 111 * UNIT);
        assertGt(_worth(a), 150 * UNIT);
        _assertBacked();
    }

    function test_aStakeJustBeforeADefaultGetsLittleOfTheHeldYield() public {
        (,, uint256 loanId) = _stakedWithHeldYield(100 * UNIT);
        address m = _holderOutsideVault(10_000 * UNIT, 5);
        _midEpoch1(200);

        vm.startPrank(m);
        plUsd.approve(address(sPlUsd), 10_000 * UNIT);
        sPlUsd.deposit(10_000 * UNIT, m);
        vm.stopPrank();
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);

        vm.roll(201);
        uint256 shares = sPlUsd.balanceOf(m);
        vm.prank(m);
        sPlUsd.redeem(shares, m, m);

        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(loanId);
        uint256 claim = pocketData.held * sPlUsd.balanceAt(m, 200) / pocketData.supplyAtSnapshot;
        uint256 total = plUsd.balanceOf(m) + claim;
        assertGt(total, 10_000 * UNIT);
        assertLt(total, 10_002 * UNIT);
    }

    function test_anExpenseThatWouldEmptyTheVaultTakesTheHeldYieldFirst() public {
        (address a, address b,) = _stakedWithHeldYield(0);
        vm.roll(200);
        vm.warp(YIELD_EPOCH + 3 days);
        _expense(1_200 * UNIT, 5);

        assertEq(sPlUsd.totalAssets(), 100 * UNIT);
        assertEq(minterReader.pendingYield(), 0);
        assertEq(minterReader.unabsorbedTotal(), 0);
        assertEq(plUsd.balanceOf(b), 1_000 * UNIT);
        _assertBacked();

        vm.roll(201);
        (address m,) = _wireInLp(UNIT, 6);
        _assertAbout(_worth(m), UNIT);
        _assertAbout(_worth(a), 100 * UNIT);
    }

    function test_anExpenseTheHeldYieldCoversLeavesTheSharePriceAlone() public {
        (address a,,) = _stakedWithHeldYield(0);
        vm.roll(200);
        vm.warp(YIELD_EPOCH + 3 days);
        _expense(200 * UNIT, 5);

        assertEq(sPlUsd.totalAssets(), 1_030 * UNIT);
        _assertAbout(_worth(a), 1_030 * UNIT);
        assertEq(minterReader.pendingYield(), 70 * UNIT);
        _assertBacked();

        vm.warp(2 * YIELD_EPOCH + 1);
        minter.releaseYield();
        _assertAbout(_worth(a), 1_100 * UNIT);
    }

    function test_aDefaultTakesTheHeldYieldWithTheMinterPaused() public {
        (,, uint256 loanId) = _stakedWithHeldYield(1_200 * UNIT);
        _midEpoch1(200);

        vm.prank(minterOps);
        minter.pause();

        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);

        assertEq(pocket.pocket(loanId).held, 1_200 * UNIT);
        assertEq(sPlUsd.totalAssets(), 100 * UNIT);
        assertEq(minterReader.pendingYield(), 0);
        _assertBacked();
    }

    function test_aLossThatEmptiesTheVaultRefusesStakes() public {
        (, address x, address c) = _emptiedByALoss();
        bytes4 impaired = StakedPipelineUSD.StakedPipelineUSDVaultImpaired.selector;

        assertEq(sPlUsd.maxDeposit(x), 0);
        assertEq(sPlUsd.maxMint(x), 0);
        vm.startPrank(x);
        plUsd.approve(address(sPlUsd), UNIT);
        vm.expectRevert(impaired);
        sPlUsd.deposit(100, x);
        vm.expectRevert(impaired);
        sPlUsd.mintWithMax(SHARE_UNIT, UNIT, x);
        vm.stopPrank();
        vm.startPrank(c);
        plUsd.approve(address(sPlUsd), 1_000 * UNIT);
        vm.expectRevert(impaired);
        sPlUsd.deposit(1_000 * UNIT, c);
        vm.stopPrank();

        address lp = _newLp();
        vm.prank(mintCaller);
        vm.expectRevert(impaired);
        minter.recordWireIn(lp, UNIT, 0, _h(6));

        uint256 id = _escrow(UNIT, 7);
        vm.prank(minterOps);
        vm.expectRevert(impaired);
        minter.assignWireIn(id, lp);

        vm.prank(c);
        plUsd.transfer(address(sPlUsd), 10 * UNIT);
        assertEq(sPlUsd.maxDeposit(lp), type(uint256).max);
        vm.prank(minterOps);
        minter.assignWireIn(id, lp);
        _assertAbout(_worth(lp), UNIT);
        _assertBacked();
    }

    function test_incomeVestingIntoAnEmptiedVaultReopensIt() public {
        (address a, address x, address c) = _emptiedByALoss();
        vm.roll(201);
        vm.warp(12 * YIELD_EPOCH + 1_010);
        _mintYield(100 * UNIT);

        vm.roll(300);
        vm.warp(13 * YIELD_EPOCH + 2 days);
        assertEq(sPlUsd.maxDeposit(x), 0);
        vm.startPrank(x);
        plUsd.approve(address(sPlUsd), 100);
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDVaultImpaired.selector);
        sPlUsd.deposit(100, x);
        vm.stopPrank();

        vm.roll(301);
        vm.warp(13 * YIELD_EPOCH + 3 days + 60);
        assertEq(sPlUsd.maxDeposit(c), type(uint256).max);
        uint256 aAtReopen = _worth(a);
        vm.startPrank(c);
        plUsd.approve(address(sPlUsd), 1_000 * UNIT);
        sPlUsd.deposit(1_000 * UNIT, c);
        vm.stopPrank();

        vm.roll(400);
        vm.warp(14 * YIELD_EPOCH);
        minter.releaseYield();
        uint256 aShares = sPlUsd.balanceOf(a);
        vm.prank(a);
        uint256 aOut = sPlUsd.redeem(aShares, a, a);
        uint256 cShares = sPlUsd.balanceOf(c);
        vm.prank(c);
        uint256 cOut = sPlUsd.redeem(cShares, c, c);

        assertGe(aAtReopen, 10 * UNIT);
        assertGe(aOut, aAtReopen);
        assertLt(aOut, 109 * UNIT / 10);
        _assertAbout(aOut + cOut, 1_100 * UNIT);
        _assertBacked();
    }

    function test_aCuredLoanDefaultedAgainstAnEmptiedVaultIsCarvedOutOnRedefault() public {
        (,, address c) = _emptiedByALoss();
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 6);
        _default(loanId);
        assertFalse(pocket.hasHolders(loanId));
        vm.prank(loanRegistryManager);
        loanRegistry.cure(loanId);

        _reopenFor(c, 1_000 * UNIT);
        _default(loanId);
        assertEq(pocket.pocket(loanId).held, 500 * UNIT);

        _writeDown(loanId, 500 * UNIT);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        assertEq(minterReader.unabsorbedTotal(), 0);
        _assertBacked();
    }

    function test_aCuredLoanIsToppedUpOnRedefault() public {
        _wireInLp(300 * UNIT, 1);
        address c = _holderOutsideVault(1_000 * UNIT, 2);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 500 * UNIT, 3);
        vm.roll(200);
        vm.warp(12 * YIELD_EPOCH + 1_000);
        _default(loanId);
        assertEq(pocket.uncovered(loanId), 200 * UNIT);
        vm.prank(loanRegistryManager);
        loanRegistry.cure(loanId);

        _reopenFor(c, 1_000 * UNIT);
        _default(loanId);
        assertEq(pocket.uncovered(loanId), 0);
        assertEq(pocket.reversalPockets(loanId)[0].outstanding, 200 * UNIT);

        _writeDown(loanId, 300 * UNIT);
        assertEq(loanRegistryReader.unabsorbedTotal(), 0);
        assertEq(pocket.pocket(loanId).held, 0);
        assertEq(pocket.pocket(pocket.reversalPockets(loanId)[0].pocketId).held, 200 * UNIT);
        _assertPocketsBacked(loanId);
        _assertBacked();
    }

    function testFuzz_aRedefaultCarvesTheGapAndWriteDownsTakeItBeforeLeavingALoss(
        uint256 staked,
        uint256 drawn,
        uint256 recovered,
        uint256 repaid,
        uint256 restaked,
        uint256 written
    ) public {
        staked = bound(staked, 1, 1_000) * UNIT;
        drawn = bound(drawn, 2, 1_000) * UNIT;
        restaked = bound(restaked, 1, 1_000) * UNIT;
        _wireInLp(staked, 1);
        address c = _holderOutsideVault(drawn + restaked, 2);
        uint256 loanId = _drawLoan();
        _disburse(loanId, drawn, 3);
        vm.roll(200);
        vm.warp(12 * YIELD_EPOCH + 1_000);
        _default(loanId);

        recovered = bound(recovered, 0, drawn - 1);
        if (recovered != 0) _recover(loanId, recovered, 0, 4);
        vm.prank(loanRegistryManager);
        loanRegistry.cure(loanId);
        repaid = bound(repaid, 0, drawn - recovered - 1);
        if (repaid != 0) _recover(loanId, repaid, 0, 5);

        _reopenFor(c, restaked);
        uint256 gap = pocket.uncovered(loanId);
        _default(loanId);
        uint256 left = pocket.uncovered(loanId);
        assertLe(left, gap);
        if (left != 0) assertEq(plUsd.balanceOf(address(sPlUsd)), 0);

        uint256 own = pocket.pocket(loanId).held;
        PocketUpgradeable.ReversalPocket[] memory topUps = pocket.reversalPockets(loanId);
        for (uint256 i; i < topUps.length; ++i) {
            own += pocket.pocket(topUps[i].pocketId).held;
        }
        written = bound(written, 1, loanRegistry.outstanding(loanId));
        _writeDown(loanId, written);
        uint256 unabsorbed = written > own ? written - own : 0;
        assertEq(loanRegistryReader.unabsorbedTotal(), unabsorbed);
        _assertPocketsBacked(loanId);
        assertEq(plUsd.totalSupply() + minterReader.pendingFees(), _minterAssets() + unabsorbed);
    }

    function test_aDefaultThatEmptiesTheVaultRefusesStakes() public {
        _wireInLp(1_000 * UNIT, 1);
        address c = _holderOutsideVault(1_000 * UNIT, 2);
        uint256 loanId = _drawLoan();
        _disburse(loanId, 1_000 * UNIT, 3);
        vm.roll(200);
        skip(YEAR);

        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);
        assertEq(sPlUsd.totalAssets(), 0);

        vm.roll(201);
        assertEq(sPlUsd.maxDeposit(c), 0);
        vm.startPrank(c);
        plUsd.approve(address(sPlUsd), 100);
        vm.expectRevert(StakedPipelineUSD.StakedPipelineUSDVaultImpaired.selector);
        sPlUsd.deposit(100, c);
        vm.stopPrank();
        _assertBacked();
    }

    function _h(uint256 n) private pure returns (bytes32) {
        return bytes32(n);
    }

    function _newLp() private returns (address lp) {
        lp = makeAddr(string.concat("lp", vm.toString(++lps)));

        vm.prank(whitelistAdmin);
        whitelistRegistry.allow(lp);
    }

    function _holderOutsideVault(uint256 amount, uint256 refN) private returns (address lp) {
        (lp,) = _wireInLp(amount, refN);
        vm.startPrank(lp);
        sPlUsd.redeem(sPlUsd.balanceOf(lp), lp, lp);
        vm.stopPrank();
        assertEq(plUsd.balanceOf(lp), amount);
    }

    function _expense(uint256 amount, uint256 refN) private {
        vm.prank(minterOps);
        minter.recordExpense(amount, 0, _h(refN));
    }

    function _bounces(
        uint256 staked,
        uint256 outside,
        uint256 disbursed,
        uint256[5] memory principals,
        uint8 reversed,
        bool booked,
        bool lateFirst
    ) private returns (uint256 paid, uint256 unabsorbed) {
        (address a,) = _wireInLp(staked, 1);
        if (outside != 0) _holderOutsideVault(outside, 2);
        uint256 loanId = _drawLoan();
        _disburse(loanId, disbursed, 3);

        uint256[5] memory repaymentIds;
        for (uint256 i; i < principals.length; ++i) {
            if (i == 2) _default(loanId);
            if (principals[i] == 0 || (_isReversed(reversed, i) && !booked)) continue;
            repaymentIds[i] = _recover(loanId, principals[i], 0, 10 + i);
        }

        for (uint256 i; i < principals.length; ++i) {
            uint256 index = lateFirst ? principals.length - 1 - i : i;
            if (principals[index] == 0 || !_isReversed(reversed, index) || !booked) continue;
            vm.prank(minterOps);
            minter.reverseRepay(loanId, repaymentIds[index], _h(20 + index));
            vm.roll(vm.getBlockNumber() + 1);
        }

        skip(FEE_DELAY);
        paid = _claimAll(loanId, a);
        uint256 left = loanRegistry.outstanding(loanId);
        if (left != 0) _writeDown(loanId, left);
        _assertPocketsBacked(loanId);

        return (paid + _worth(a), loanRegistryReader.unabsorbedTotal());
    }

    function _bouncesOverTime(
        uint256[3] memory amounts,
        uint256[6] memory principals,
        uint256[6] memory gaps,
        uint256[6] memory delays,
        uint8 reversed,
        bool booked
    ) private returns (uint256 paid, uint256 unabsorbed) {
        (address a,) = _wireInLp(amounts[0], 1);
        if (amounts[1] != 0) _holderOutsideVault(amounts[1], 2);
        uint256 loanId = _drawLoan();
        _disburse(loanId, amounts[2], 3);

        uint256[6] memory repaymentIds;
        uint256[6] memory bookedOn;
        for (uint256 i = 1; i < principals.length; ++i) {
            bookedOn[i] = bookedOn[i - 1] + gaps[i];
        }

        for (uint256 day; day <= bookedOn[5] + 14; ++day) {
            for (uint256 i; i < principals.length; ++i) {
                if (principals[i] == 0 || !_isReversed(reversed, i) || !booked) continue;
                if (day != bookedOn[i] + delays[i]) continue;
                vm.prank(minterOps);
                minter.reverseRepay(loanId, repaymentIds[i], _h(20 + i));
                vm.roll(vm.getBlockNumber() + 1);
            }
            for (uint256 i; i < principals.length; ++i) {
                if (day == 0 && i == 2) _default(loanId);
                if (day == bookedOn[i] && principals[i] != 0 && (booked || !_isReversed(reversed, i))) {
                    repaymentIds[i] = _recover(loanId, principals[i], 0, 10 + i);
                }
            }
            paid += _claimAll(loanId, a);
            skip(1 days);
        }

        skip(FEE_DELAY);
        paid += _claimAll(loanId, a);
        uint256 left = loanRegistry.outstanding(loanId);
        if (left != 0) _writeDown(loanId, left);
        _assertPocketsBacked(loanId);

        return (paid + _worth(a), loanRegistryReader.unabsorbedTotal());
    }

    function _isReversed(uint8 reversed, uint256 index) private pure returns (bool) {
        return reversed >> index & 1 != 0;
    }

    function _claimAll(uint256 loanId, address holder) private returns (uint256 paid) {
        PocketUpgradeable.ReversalPocket[] memory reversals = pocket.reversalPockets(loanId);
        vm.startPrank(holder);
        paid = pocket.claim(loanId, address(0));
        for (uint256 i; i < reversals.length; ++i) {
            paid += pocket.claim(reversals[i].pocketId, address(0));
        }
        vm.stopPrank();
    }

    function _assertPocketsBacked(uint256 loanId) private view {
        PocketUpgradeable.ReversalPocket[] memory reversals = pocket.reversalPockets(loanId);
        uint256 owed = _owed(loanId);
        for (uint256 i; i < reversals.length; ++i) {
            owed += _owed(reversals[i].pocketId);
        }
        assertEq(plUsd.balanceOf(address(pocket)), owed);
    }

    function _owed(uint256 pocketId) private view returns (uint256) {
        PocketUpgradeable.PocketData memory pocketData = pocket.pocket(pocketId);
        return pocketData.held + pocketData.reserved + pocketData.releasedTotal - pocketData.claimedTotal;
    }

    function _default(uint256 loanId) private {
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(loanId);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _writeDown(uint256 loanId, uint256 amount) private {
        vm.prank(loanRegistryManager);
        loanRegistry.writeDown(loanId, amount);
    }

    function _twoDefaults(uint256 olderAmount, uint256 youngerAmount) private returns (uint256 older, uint256 younger) {
        older = _drawLoan();
        _disburse(older, olderAmount, 3);
        younger = _drawLoan();
        _disburse(younger, youngerAmount, 4);
        skip(YEAR);

        vm.roll(200);
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(older);
        vm.roll(201);
        vm.prank(loanRegistryManager);
        loanRegistry.setDefault(younger);
    }

    function _expenseAndRecoveries(bool expenseFirst, bool settleFirst)
        private
        returns (uint256 claimed, uint256 unabsorbed)
    {
        (address a,) = _wireInLp(150 * UNIT, 1);
        _holderOutsideVault(50 * UNIT, 2);
        _holderOutsideVault(20 * UNIT, 5);
        (uint256 older, uint256 younger) = _twoDefaults(100 * UNIT, 100 * UNIT);
        assertEq(pocket.pocket(younger).held, 50 * UNIT);

        vm.roll(300);
        if (expenseFirst) _expense(20 * UNIT, 6);
        _recover(older, 100 * UNIT, 0, 7);
        _recover(younger, 30 * UNIT, 0, 8);
        if (!expenseFirst) {
            assertEq(pocket.releasable(older), 30 * UNIT);
            if (settleFirst) assertEq(pocket.settle(older), 30 * UNIT);
            _expense(20 * UNIT, 6);
        }
        vm.prank(loanRegistryManager);
        loanRegistry.writeDown(younger, 70 * UNIT);
        pocket.settle(older);

        unabsorbed = loanRegistryReader.unabsorbedTotal() + minterReader.unabsorbedTotal();
        assertEq(plUsd.totalSupply() + minterReader.pendingFees() - _minterAssets(), unabsorbed);
        skip(FEE_DELAY);
        vm.prank(a);
        claimed = pocket.claim(older, address(0));
    }

    function _writeDownAfterARecovery(bool settleFirst) private returns (uint256 paid, uint256 claimed) {
        (address a,) = _wireInLp(1_000 * UNIT, 1);
        _escrow(200 * UNIT, 2);
        uint256 recovered = _drawLoan();
        _disburse(recovered, 300 * UNIT, 3);
        uint256 middle = _drawLoan();
        _disburse(middle, 300 * UNIT, 4);
        uint256 younger = _drawLoan();
        _disburse(younger, 600 * UNIT, 5);
        _default(recovered);
        _default(middle);
        _default(younger);
        assertEq(pocket.uncovered(younger), 200 * UNIT);

        _recover(recovered, 300 * UNIT, 0, 6);
        _recover(younger, 100 * UNIT, 0, 7);
        assertEq(pocket.releasable(recovered), 100 * UNIT);
        if (settleFirst) pocket.settle(recovered);

        uint256 burnedBefore = pocket.pocket(recovered).burnedTotal;
        _writeDown(younger, 500 * UNIT);
        paid = pocket.pocket(recovered).burnedTotal - burnedBefore;

        _recover(middle, 300 * UNIT, 0, 8);
        pocket.settle(recovered);
        skip(FEE_DELAY);
        vm.prank(a);
        claimed = pocket.claim(recovered, address(0));
        _assertBacked();
    }

    function _defaultAfterRecoveries(bool settleFirst) private returns (uint256 claimed, uint256 unabsorbed) {
        (address a,) = _wireInLp(600 * UNIT, 1);
        _holderOutsideVault(900 * UNIT, 2);
        uint256 older = _drawLoan();
        _disburse(older, 500 * UNIT, 3);
        uint256 younger = _drawLoan();
        _disburse(younger, 500 * UNIT, 4);
        uint256 latest = _drawLoan();
        _disburse(latest, 500 * UNIT, 5);
        _default(older);
        _default(younger);
        assertEq(pocket.uncovered(younger), 400 * UNIT);

        _recover(older, 500 * UNIT, 0, 6);
        _recover(younger, 500 * UNIT, 0, 7);
        assertEq(pocket.releasable(older), 400 * UNIT);
        if (settleFirst) pocket.settle(older);

        _default(latest);
        _writeDown(latest, 500 * UNIT);
        pocket.settle(older);
        unabsorbed = loanRegistryReader.unabsorbedTotal();
        assertEq(plUsd.totalSupply() + minterReader.pendingFees() - _minterAssets(), unabsorbed);
        skip(FEE_DELAY);
        claimed = _claimAll(older, a) + _claimAll(younger, a);
    }

    function _stakedWithHeldYield() private {
        _wireInLp(1_000, 1);
        vm.warp(10 days);
        _mintYield(300);
    }

    function _stakedWithHeldYield(uint256 loan) private returns (address a, address b, uint256 loanId) {
        (a,) = _wireInLp(1_000 * UNIT, 1);
        b = _holderOutsideVault(1_000 * UNIT, 2);
        if (loan != 0) {
            loanId = _drawLoan(2_000 * UNIT);
            _disburse(loanId, loan, 3);
        }
        vm.warp(10 days);
        _mintYield(300 * UNIT);
    }

    function _midEpoch1(uint256 blockNumber) private {
        vm.roll(blockNumber);
        vm.warp(YIELD_EPOCH + YIELD_EPOCH / 2);
    }

    function _assertSchedule(uint256 epoch, uint256 accruing, uint256 vesting, uint256 released) private view {
        YieldVesting.Schedule memory schedule = minterReader.yieldSchedule();
        assertEq(schedule.epoch, epoch);
        assertEq(schedule.accruing, accruing);
        assertEq(schedule.vesting, vesting);
        assertEq(schedule.released, released);
    }

    function _emptiedByALoss() private returns (address a, address x, address c) {
        (a,) = _wireInLp(1_000 * UNIT, 1);
        x = _holderOutsideVault(UNIT, 2);
        c = _holderOutsideVault(1_000 * UNIT, 3);
        vm.roll(200);
        vm.warp(12 * YIELD_EPOCH + 1_000);
        _expense(1_000 * UNIT, 5);
        assertEq(sPlUsd.totalAssets(), 0);
        assertGt(sPlUsd.balanceOf(a), 0);
        assertEq(minterReader.unabsorbedTotal(), 0);
    }

    function _reopenFor(address lp, uint256 amount) private {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(12 * YIELD_EPOCH + 1_010);
        _mintYield(100 * UNIT);
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(13 * YIELD_EPOCH + 3 days + 60);
        vm.startPrank(lp);
        plUsd.approve(address(sPlUsd), amount);
        sPlUsd.deposit(amount, lp);
        vm.stopPrank();
    }

    function _worth(address holder) private view returns (uint256) {
        return sPlUsd.previewRedeem(sPlUsd.balanceOf(holder));
    }

    function _assertAbout(uint256 actual, uint256 expected) private pure {
        assertLe(actual, expected);
        assertLe(expected - actual, 1);
    }

    function _registerDeal(uint256 loanId) private {
        vm.prank(loanRegistryManager);
        dealTokenFactory.registerDeal(loanId);
    }

    function _escrow(uint256 amount, uint256 refN) private returns (uint256 id) {
        vm.prank(mintCaller);
        return minter.recordWireIn(address(minter), amount, 0, _h(refN));
    }

    function _wireInLp(uint256 amount, uint256 refN) private returns (address lp, uint256 id) {
        lp = _newLp();

        vm.prank(mintCaller);
        id = minter.recordWireIn(lp, amount, 0, _h(refN));
    }

    function _drawLoan() private returns (uint256 loanId) {
        loanId = _drawUnregisteredLoan();
        _registerDeal(loanId);
    }

    function _drawLoan(uint256 tranche) private returns (uint256 loanId) {
        loanId = _drawUnregisteredLoan(tranche);
        _registerDeal(loanId);
    }

    function _drawUnregisteredLoan() private returns (uint256 loanId) {
        return _drawUnregisteredLoan(SENIOR_TRANCHE);
    }

    function _drawUnregisteredLoan(uint256 tranche) private returns (uint256 loanId) {
        ILoanRegistry.ImmutableLoanData memory economics = ILoanRegistry.ImmutableLoanData({
            borrowerRef: _h(9),
            originalFacilitySize: tranche + 200_000_000,
            originalSeniorTranche: tranche,
            originalEquityTranche: 200_000_000,
            originalOfftakerPrice: tranche + 200_000_000,
            seniorInterestRate: 100_000,
            originationDate: uint64(vm.getBlockTimestamp()),
            originalMaturityDate: uint64(vm.getBlockTimestamp() + YEAR)
        });

        vm.prank(loanRegistryManager);
        return loanRegistry.drawLoan("metadataURI", economics);
    }

    function _disburse(uint256 loanId, uint256 amount, uint256 refN) private returns (uint256 entryId) {
        vm.prank(minterOps);
        return minter.disburse(loanId, amount, 0, _h(refN));
    }

    function _repaymentData() private pure returns (ILoanRegistry.RepaymentData memory) {
        return ILoanRegistry.RepaymentData({
            offtakerReceived: 100_000_000,
            seniorPrincipalRepaid: 44_000_000,
            seniorInterest: 50_000_000,
            equityDistributed: 0,
            mgmtFee: 1_000_000,
            perfFee: 2_000_000,
            oetAlloc: 3_000_000
        });
    }

    function _loanReadyToRepay() private returns (uint256 loanId) {
        _wireInLp(SENIOR_TRANCHE, 1);
        loanId = _drawLoan();
        _disburse(loanId, SENIOR_TRANCHE, 2);
        skip(YEAR);
    }

    function _carveOut(uint256 loanId) private {
        vm.startPrank(loanRegistryManager);
        loanRegistry.setDefault(loanId);
        loanRegistry.cure(loanId);
        vm.stopPrank();

        vm.roll(vm.getBlockNumber() + 1);
    }

    function _repay(uint256 loanId, uint256 refN) private returns (uint256 repaymentId) {
        ILoanRegistry.RepaymentData memory repaymentData = _repaymentData();

        vm.prank(mintCaller);
        return minter.repay(loanId, repaymentData, 0, _h(refN), 0);
    }

    function _recover(uint256 loanId, uint256 principal, uint256 interest, uint256 refN)
        private
        returns (uint256 repaymentId)
    {
        ILoanRegistry.RepaymentData memory repaymentData;
        repaymentData.offtakerReceived = principal + interest;
        repaymentData.seniorPrincipalRepaid = principal;
        repaymentData.seniorInterest = interest;

        vm.prank(mintCaller);
        return minter.repay(loanId, repaymentData, 0, _h(refN), 0);
    }

    function _repayInterest(uint256 loanId, uint256 amount, uint256 refN) private {
        ILoanRegistry.RepaymentData memory repaymentData;
        repaymentData.offtakerReceived = amount;
        repaymentData.seniorInterest = amount;

        vm.prank(mintCaller);
        minter.repay(loanId, repaymentData, 0, _h(refN), 0);
    }

    function _repayWithoutFees(uint256 loanId, uint256 refN) private returns (uint256 repaymentId) {
        ILoanRegistry.RepaymentData memory repaymentData = _repaymentData();
        repaymentData.offtakerReceived = 94_000_000;
        repaymentData.mgmtFee = 0;
        repaymentData.perfFee = 0;
        repaymentData.oetAlloc = 0;

        vm.prank(mintCaller);
        return minter.repay(loanId, repaymentData, 0, _h(refN), 0);
    }

    function _fundCustody(uint256 amount) private returns (address custodianWallet) {
        custodianWallet = makeAddr("custodianWallet");
        deal(address(usdc), custodianWallet, amount);

        address[] memory custodians = new address[](2);
        custodians[0] = yieldCustody;
        custodians[1] = custodianWallet;

        vm.prank(admin);
        minter.setCustodians(custodians);
    }

    function _assertBacked() private view {
        assertEq(plUsd.totalSupply() + minterReader.pendingFees(), _minterAssets());
    }

    function _minterAssets() private view returns (uint256 totalAssets) {
        totalAssets = minterReader.bankCash() + minterReader.inFlight() + loanRegistryReader.outstandingTotal();
        address[] memory custodians = minterReader.custodians();
        for (uint256 i; i < custodians.length; ++i) {
            totalAssets += usdc.balanceOf(custodians[i]);
        }
    }
}
