// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {StorageSlot} from "@openzeppelin/contracts/utils/StorageSlot.sol";

import {RateLimiterUpgradeable} from "../depositManager/RateLimiterUpgradeable.sol";
import {IDealTokenFactory} from "../interfaces/IDealTokenFactory.sol";
import {ILoanRegistry} from "../interfaces/ILoanRegistry.sol";
import {IPipelineUSD} from "../interfaces/IPipelineUSD.sol";
import {IPocket} from "../interfaces/IPocket.sol";
import {IStakedPipelineUSD} from "../interfaces/IStakedPipelineUSD.sol";
import {YieldVesting} from "./YieldVesting.sol";

abstract contract MinterUpgradeable is RateLimiterUpgradeable, PausableUpgradeable {
    using SafeERC20 for IPipelineUSD;
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    using SafeCast for int256;

    uint256 internal constant FEE_DELAY = 14 days;

    enum WireInStatus {
        Direct,
        Escrowed,
        Assigned,
        Returned
    }

    enum WireOutStatus {
        Pending,
        Settled,
        Cancelled
    }

    enum RampDirection {
        UsdcToBank,
        BankToUsdc
    }

    enum CashReason {
        Disbursed,
        DisbursementReversed,
        Income,
        Expense,
        Correction
    }

    struct WireIn {
        WireInStatus status;
        uint256 amount;
    }

    struct WireOut {
        address lp;
        WireOutStatus status;
        uint256 amount;
    }

    struct Ramp {
        RampDirection direction;
        bool closed;
        uint256 amount;
    }

    struct Disbursement {
        uint256 loanId;
        uint256 amount;
        bool reversed;
    }

    struct Repayment {
        uint256 feeShares;
        uint256 fees;
        uint256 released;
        bool toPocket;
        uint64 feeUnlocksAt;
    }

    struct PendingFee {
        uint256 amount;
        uint64 unlocksAt;
    }

    struct AddressesConfig {
        address plUsd;
        address stakedPlUsd;
        address loanRegistry;
        address pocket;
        address usdc;
        address treasury;
        address factory;
    }

    event WireInRecorded(
        uint256 indexed id, address indexed receiver, uint256 amount, uint64 valueDate, bytes32 refHash
    );
    event WireInAssigned(uint256 indexed id, address indexed receiver);
    event WireInReturned(uint256 indexed id, uint256 amount, bytes32 refHash);
    event CashDisbursed(uint256 indexed loanId, uint256 entryId, uint256 amount, uint64 valueDate, bytes32 refHash);
    event CashDisbursementReversed(
        uint256 indexed loanId, uint256 entryId, uint256 originalId, uint256 amount, bytes32 refHash
    );
    event CashRepaid(
        uint256 indexed loanId,
        uint256 repaymentId,
        uint256 saleId,
        uint256 cash,
        uint256 fees,
        uint64 valueDate,
        bytes32 refHash
    );
    event CashRepaymentReversed(uint256 indexed loanId, uint256 repaymentId, uint256 cash, bytes32 refHash);
    event WireOutRequested(uint256 indexed id, address indexed lp, uint256 amount);
    event WireOutSettled(uint256 indexed id, uint256 amount, uint64 valueDate, bytes32 refHash);
    event WireOutCancelled(uint256 indexed id);
    event RampOpened(uint256 indexed id, RampDirection direction, uint256 amount, bytes32 refHash);
    event RampClosed(uint256 indexed id, uint256 received, uint256 loss, bytes32 refHash);
    event CashRecorded(CashReason indexed reason, uint256 entryId, int256 delta, uint64 valueDate, bytes32 refHash);
    event CashCorrected(uint256 indexed originalId, uint256 entryId, int256 delta, bytes32 reasonHash);
    event MintCorrected(uint256 amount, bytes32 refHash);
    event LossAbsorbed(uint256 requested, uint256 pulled, uint256 covered);
    event YieldBooked(uint256 indexed epoch, uint256 amount, bytes32 refHash);
    event YieldReleased(uint256 amount);
    event FeeStaked(uint256 indexed loanId, uint256 repaymentId, uint256 amount, uint256 shares);
    event TreasurySet(address treasury);
    event CustodiansSet(address[] custodians);
    event YieldCustodiansSet(address source, address destination);

    error MinterZeroAddress();
    error MinterSameValue();
    error MinterInvalidAmount();
    error MinterMissingRef();
    error MinterRefHashSeen();
    error MinterInsufficientBankCash(uint256 amount, uint256 bankCash);
    error MinterNonExistentWireIn();
    error MinterNonExistentWireOut();
    error MinterNonExistentRamp();
    error MinterNonExistentCashEntry();
    error MinterWrongWireStatus();
    error MinterReceiverNotAllowed(address receiver);
    error MinterAmountMismatch(uint256 expected);
    error MinterInsufficientCustody(uint256 custody);
    error MinterReceivedExceedsAmount(uint256 amount);
    error MinterRampClosed();
    error MinterAlreadyReversed();
    error MinterWrongEntry();
    error MinterPulledMoreThanRequested(uint256 requested, uint256 pulled);
    error MinterCoveredMoreThanRequested(uint256 requested, uint256 covered);
    error MinterNoPendingFee();
    error MinterFeeLocked();

    /// @custom:storage-location erc7201:pipeline.storage.Minter
    struct MinterStorage {
        IPipelineUSD plUsd;
        IStakedPipelineUSD stakedPlUsd;
        ILoanRegistry loanRegistry;
        IPocket pocket;
        IERC20 usdc;
        address treasury;
        address factory;
        address[] custodians;
        uint256 bankCash;
        uint256 inFlight;
        uint256 unabsorbedTotal;
        uint256 nextWireInId;
        uint256 nextWireOutId;
        uint256 nextRampId;
        uint256 nextCashEntryId;
        mapping(uint256 id => WireIn) wiresIn;
        mapping(uint256 id => WireOut) wiresOut;
        mapping(uint256 id => Ramp) ramps;
        mapping(uint256 entryId => Disbursement) disbursements;
        mapping(uint256 loanId => mapping(uint256 repaymentId => Repayment)) repayments;
        mapping(bytes32 refHash => bool) refHashesSeen;
        YieldVesting.Schedule yieldSchedule;
        uint256 pendingFees;
        address yieldSource;
        address yieldDestination;
        uint256 committedCustody;
    }

    // keccak256(abi.encode(uint256(keccak256("pipeline.storage.Minter")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant MinterStorageLocation = 0x1cb61fb8c91dfac98430b399e1cf1804c4c3862229ec367a9bc71c2a7e5cc100;

    function _getMinterStorage() private pure returns (MinterStorage storage $) {
        assembly {
            $.slot := MinterStorageLocation
        }
    }

    function __Minter_init_unchained(
        address _stakedPlUsd,
        address _loanRegistry,
        address _treasury,
        address _factory,
        address _pocket,
        address _usdc
    ) internal onlyInitializing {
        if (_pocket == address(0) || _factory == address(0)) revert MinterZeroAddress();

        MinterStorage storage $ = _getMinterStorage();
        $.stakedPlUsd = IStakedPipelineUSD(_stakedPlUsd);
        $.plUsd = IPipelineUSD(IERC4626(_stakedPlUsd).asset());
        $.loanRegistry = ILoanRegistry(_loanRegistry);
        $.usdc = IERC20(_usdc);
        $.pocket = IPocket(_pocket);
        $.factory = _factory;

        _setTreasury($, _treasury);
    }

    function recordWireIn(address receiver, uint256 amount, uint64 valueDate, bytes32 refHash)
        external
        restricted
        whenNotPaused
        returns (uint256 id)
    {
        if (amount == 0) revert MinterInvalidAmount();

        MinterStorage storage $ = _getMinterStorage();
        _consumeRef($, refHash);
        _applyRateLimits(amount);
        $.bankCash += amount;
        _mintPlUsd($, address(this), amount);

        WireInStatus status = WireInStatus.Escrowed;
        if (receiver != address(this)) {
            _stakeFor($, receiver, amount);
            status = WireInStatus.Direct;
        }

        id = $.nextWireInId++;
        $.wiresIn[id] = WireIn({status: status, amount: amount});

        emit WireInRecorded(id, receiver, amount, valueDate, refHash);
    }

    function assignWireIn(uint256 id, address receiver) external restricted whenNotPaused {
        MinterStorage storage $ = _getMinterStorage();
        WireIn storage wire = _escrowedWireIn($, id);

        _stakeFor($, receiver, wire.amount);

        wire.status = WireInStatus.Assigned;

        emit WireInAssigned(id, receiver);
    }

    function returnWireIn(uint256 id, bytes32 refHash) external restricted {
        MinterStorage storage $ = _getMinterStorage();
        WireIn storage wire = _escrowedWireIn($, id);

        _consumeRef($, refHash);
        uint256 amount = wire.amount;
        _burnPlUsd($, amount);
        _subBankCash($, amount);

        wire.status = WireInStatus.Returned;

        emit WireInReturned(id, amount, refHash);
    }

    function disburse(uint256 loanId, uint256 amount, uint64 valueDate, bytes32 refHash)
        external
        restricted
        whenNotPaused
        returns (uint256 entryId)
    {
        if (amount == 0) revert MinterInvalidAmount();

        MinterStorage storage $ = _getMinterStorage();
        _consumeRef($, refHash);
        _subBankCash($, amount);

        $.loanRegistry.disburse(loanId, amount, $.nextCashEntryId);
        _syncDebt($, loanId);

        entryId = $.nextCashEntryId++;
        $.disbursements[entryId] = Disbursement({loanId: loanId, amount: amount, reversed: false});

        emit CashDisbursed(loanId, entryId, amount, valueDate, refHash);
    }

    function reverseDisburse(uint256 loanId, uint256 amount, bytes32 refHash, uint256 originalId) external restricted {
        MinterStorage storage $ = _getMinterStorage();
        Disbursement storage original = _existingDisbursement($, originalId);
        if (original.loanId != loanId || original.amount != amount) revert MinterWrongEntry();
        if (original.reversed) revert MinterAlreadyReversed();

        _consumeRef($, refHash);
        $.bankCash += amount;

        $.loanRegistry.undisburse(loanId, amount, originalId);
        _syncDebt($, loanId);

        original.reversed = true;
        uint256 entryId = $.nextCashEntryId++;

        emit CashDisbursementReversed(loanId, entryId, originalId, amount, refHash);
    }

    function repay(
        uint256 loanId,
        ILoanRegistry.RepaymentData calldata repaymentData,
        uint64 valueDate,
        bytes32 refHash,
        uint256 saleId
    ) external restricted whenNotPaused returns (uint256 repaymentId) {
        if (repaymentData.offtakerReceived < repaymentData.equityDistributed + repaymentData.seniorInterest) {
            revert MinterInvalidAmount();
        }

        uint256 cash = repaymentData.offtakerReceived - repaymentData.equityDistributed - repaymentData.seniorInterest;
        uint256 fees = repaymentData.mgmtFee + repaymentData.perfFee + repaymentData.oetAlloc;

        MinterStorage storage $ = _getMinterStorage();
        _consumeRef($, refHash);
        if (fees != 0) _applyRateLimits(fees);
        $.bankCash += cash;

        bool toPocket;
        (repaymentId, toPocket) = $.loanRegistry.recordPayment(loanId, repaymentData);

        uint256 released;
        if (toPocket) released = _releaseToPocket($, loanId, repaymentData.seniorPrincipalRepaid, 0);

        uint64 feeUnlocksAt;
        if (fees != 0) {
            feeUnlocksAt = uint64(block.timestamp + FEE_DELAY);
            $.pendingFees += fees;
        }

        _syncDebt($, loanId);

        $.repayments[loanId][repaymentId] =
            Repayment({feeShares: 0, fees: fees, released: released, toPocket: toPocket, feeUnlocksAt: feeUnlocksAt});

        emit CashRepaid(loanId, repaymentId, saleId, cash, fees, valueDate, refHash);
    }

    function reverseRepay(uint256 loanId, uint256 repaymentId, bytes32 refHash) external restricted {
        MinterStorage storage $ = _getMinterStorage();
        Repayment storage record = $.repayments[loanId][repaymentId];
        bool toPocket = record.toPocket;
        (uint256 principal,) = $.loanRegistry.unrecordPayment(loanId, repaymentId, toPocket);

        uint256 fees = record.fees;
        uint256 cash = principal + fees;
        _consumeRef($, refHash);
        _subBankCash($, cash);

        if (record.feeUnlocksAt != 0) _unbookFee($, record, fees);

        if (toPocket) $.pocket.unrelease(loanId, principal, 0);

        _syncDebt($, loanId);

        emit CashRepaymentReversed(loanId, repaymentId, cash, refHash);
    }

    function requestWireOut(uint256 amount) external whenNotPaused returns (uint256 id) {
        if (amount == 0) revert MinterInvalidAmount();

        MinterStorage storage $ = _getMinterStorage();
        $.plUsd.safeTransferFrom(msg.sender, address(this), amount);

        id = $.nextWireOutId++;
        $.wiresOut[id] = WireOut({lp: msg.sender, status: WireOutStatus.Pending, amount: amount});

        emit WireOutRequested(id, msg.sender, amount);
    }

    function settleWireOut(uint256 id, uint256 amount, uint64 valueDate, bytes32 refHash) external restricted {
        MinterStorage storage $ = _getMinterStorage();
        WireOut storage wire = _pendingWireOut($, id);
        if (amount != wire.amount) revert MinterAmountMismatch(wire.amount);

        _consumeRef($, refHash);
        _burnPlUsd($, amount);
        _subBankCash($, amount);

        wire.status = WireOutStatus.Settled;

        emit WireOutSettled(id, amount, valueDate, refHash);
    }

    function cancelWireOut(uint256 id) external restricted {
        MinterStorage storage $ = _getMinterStorage();
        WireOut storage wire = _pendingWireOut($, id);

        $.plUsd.safeTransfer(wire.lp, wire.amount);
        wire.status = WireOutStatus.Cancelled;

        emit WireOutCancelled(id);
    }

    function openRamp(RampDirection direction, uint256 amount, bytes32 refHash)
        external
        restricted
        whenNotPaused
        returns (uint256 id)
    {
        if (amount == 0) revert MinterInvalidAmount();

        MinterStorage storage $ = _getMinterStorage();
        _consumeRef($, refHash);

        if (direction == RampDirection.UsdcToBank) {
            uint256 committed = $.committedCustody + amount;
            uint256 custodyTotal = _custodyTotal($);
            if (custodyTotal < committed) revert MinterInsufficientCustody(custodyTotal);
            $.committedCustody = committed;
        } else {
            _subBankCash($, amount);
        }
        $.inFlight += amount;

        id = $.nextRampId++;
        $.ramps[id] = Ramp({direction: direction, closed: false, amount: amount});

        emit RampOpened(id, direction, amount, refHash);
    }

    function closeRamp(uint256 id, uint256 received, bytes32 refHash) external restricted {
        MinterStorage storage $ = _getMinterStorage();
        Ramp storage rampData = _existingRamp($, id);
        if (rampData.closed) revert MinterRampClosed();

        uint256 amount = rampData.amount;
        if (received > amount) revert MinterReceivedExceedsAmount(amount);

        _consumeRef($, refHash);
        $.inFlight -= amount;
        if (rampData.direction == RampDirection.UsdcToBank) {
            $.bankCash += received;
            $.committedCustody -= amount;
        }

        uint256 loss = amount - received;
        if (loss != 0) {
            _absorb($, loss);
            _recordCash($, CashReason.Expense, -loss.toInt256(), uint64(block.timestamp), refHash);
        }

        rampData.closed = true;

        emit RampClosed(id, received, loss, refHash);
    }

    function mintYield(uint256 amount, bytes32 refHash) external restricted whenNotPaused {
        _bookYield(_collectYield(amount, refHash), amount, refHash);
    }

    function mintPocketInterest(uint256 loanId, uint256 amount, bytes32 refHash) external restricted whenNotPaused {
        MinterStorage storage $ = _collectYield(amount, refHash);
        _mintPlUsd($, address($.pocket), amount);
        _releaseToPocket($, loanId, 0, amount);
    }

    function recordExpense(uint256 delta, uint64 valueDate, bytes32 refHash) external restricted {
        if (delta == 0) revert MinterInvalidAmount();

        MinterStorage storage $ = _getMinterStorage();
        _consumeRef($, refHash);
        _subBankCash($, delta);
        _absorb($, delta);

        _recordCash($, CashReason.Expense, -delta.toInt256(), valueDate, refHash);
    }

    function recordCorrection(int256 delta, bytes32 reasonHash, uint256 originalId) external restricted {
        MinterStorage storage $ = _getMinterStorage();
        _requireCashEntry($, originalId);
        _consumeRef($, reasonHash);

        uint256 _bankCash = $.bankCash;
        int256 updated = _bankCash.toInt256() + delta;
        if (updated < 0) revert MinterInsufficientBankCash((-delta).toUint256(), _bankCash);
        $.bankCash = updated.toUint256();

        emit CashCorrected(originalId, $.nextCashEntryId++, delta, reasonHash);
    }

    function correctVaultMint(uint256 amount, bytes32 refHash) external restricted {
        if (amount == 0) revert MinterInvalidAmount();

        MinterStorage storage $ = _getMinterStorage();
        _consumeRef($, refHash);
        _absorb($, amount);

        emit MintCorrected(amount, refHash);
    }

    function releaseYield() external whenNotPaused returns (uint256) {
        return _release(_getMinterStorage());
    }

    function releaseForCarveOut(uint256 amount) external restricted returns (uint256) {
        return _releaseForDefault(_getMinterStorage(), amount);
    }

    function stakeFee(uint256 loanId, uint256 repaymentId) external whenNotPaused returns (uint256 shares) {
        MinterStorage storage $ = _getMinterStorage();
        Repayment storage record = $.repayments[loanId][repaymentId];
        uint64 unlocksAt = record.feeUnlocksAt;
        if (unlocksAt == 0) revert MinterNoPendingFee();
        if (block.timestamp < unlocksAt) revert MinterFeeLocked();

        uint256 fees = record.fees;
        _unbookFee($, record, fees);
        _mintPlUsd($, address(this), fees);
        shares = _stakeFor($, $.treasury, fees);
        record.feeShares = shares;

        emit FeeStaked(loanId, repaymentId, fees, shares);
    }

    function setTreasury(address newTreasury) external restricted {
        _setTreasury(_getMinterStorage(), newTreasury);
    }

    function setCustodians(address[] calldata newCustodians) external restricted {
        for (uint256 i; i < newCustodians.length; ++i) {
            if (newCustodians[i] == address(0)) revert MinterZeroAddress();
            for (uint256 j; j < i; ++j) {
                if (newCustodians[j] == newCustodians[i]) revert MinterSameValue();
            }
        }
        _getMinterStorage().custodians = newCustodians;

        emit CustodiansSet(newCustodians);
    }

    function setYieldCustodians(address source, address destination) external restricted {
        if (source == address(0) || destination == address(0)) revert MinterZeroAddress();
        if (source == destination) revert MinterSameValue();

        MinterStorage storage $ = _getMinterStorage();
        $.yieldSource = source;
        $.yieldDestination = destination;

        emit YieldCustodiansSet(source, destination);
    }

    function pause() external restricted {
        _pause();
    }

    function unpause() external restricted {
        _unpause();
    }

    function releasableYield() external view returns (uint256 due) {
        (, due) = YieldVesting.current(_getMinterStorage().yieldSchedule, block.timestamp);
    }

    function extsload(bytes32 slot) external view returns (bytes32) {
        return StorageSlot.getBytes32Slot(slot).value;
    }

    function _setTreasury(MinterStorage storage $, address newTreasury) private {
        if (newTreasury == address(0)) revert MinterZeroAddress();
        if ($.treasury == newTreasury) revert MinterSameValue();
        $.treasury = newTreasury;

        emit TreasurySet(newTreasury);
    }

    function _consumeRef(MinterStorage storage $, bytes32 refHash) private {
        if (refHash == bytes32(0)) revert MinterMissingRef();
        if ($.refHashesSeen[refHash]) revert MinterRefHashSeen();
        $.refHashesSeen[refHash] = true;
    }

    function _mintPlUsd(MinterStorage storage $, address to, uint256 amount) private {
        $.plUsd.mint(to, amount);
    }

    function _burnPlUsd(MinterStorage storage $, uint256 amount) private {
        $.plUsd.burn(amount);
    }

    function _releaseToPocket(MinterStorage storage $, uint256 loanId, uint256 principal, uint256 interest)
        private
        returns (uint256)
    {
        return $.pocket.release(loanId, principal, interest);
    }

    function _subBankCash(MinterStorage storage $, uint256 amount) private {
        uint256 _bankCash = $.bankCash;
        if (amount > _bankCash) revert MinterInsufficientBankCash(amount, _bankCash);
        $.bankCash = _bankCash - amount;
    }

    function _stakeFor(MinterStorage storage $, address receiver, uint256 amount) private returns (uint256 shares) {
        IPipelineUSD _plUsd = $.plUsd;
        if (!_plUsd.hasAccess(receiver)) revert MinterReceiverNotAllowed(receiver);

        _release($);
        IStakedPipelineUSD _stakedPlUsd = $.stakedPlUsd;
        _plUsd.forceApprove(address(_stakedPlUsd), amount);
        return _stakedPlUsd.deposit(amount, receiver);
    }

    function _absorb(MinterStorage storage $, uint256 amount) private {
        if (amount == 0) return;

        _releaseForLoss($, amount);
        uint256 pulled = $.stakedPlUsd.pull(amount);
        if (pulled > amount) revert MinterPulledMoreThanRequested(amount, pulled);
        if (pulled != 0) _burnPlUsd($, pulled);

        uint256 shortfall = amount - pulled;
        uint256 covered;
        if (shortfall != 0) {
            covered = $.pocket.cover(shortfall);
            if (covered > shortfall) revert MinterCoveredMoreThanRequested(shortfall, covered);
        }
        $.unabsorbedTotal += shortfall - covered;

        emit LossAbsorbed(amount, pulled, covered);
    }

    function _release(MinterStorage storage $) private returns (uint256) {
        (YieldVesting.Schedule memory schedule, uint256 due) = YieldVesting.current($.yieldSchedule, block.timestamp);
        return _sendYield($, schedule, due);
    }

    function _releaseForLoss(MinterStorage storage $, uint256 amount) private {
        (YieldVesting.Schedule memory schedule, uint256 due) = YieldVesting.current($.yieldSchedule, block.timestamp);
        uint256 held = YieldVesting.held(schedule);
        _releaseEarly($, schedule, due, held, Math.min(amount, held));
    }

    function _releaseForDefault(MinterStorage storage $, uint256 amount) private returns (uint256) {
        (YieldVesting.Schedule memory schedule, uint256 due) = YieldVesting.current($.yieldSchedule, block.timestamp);
        uint256 held = YieldVesting.held(schedule);
        uint256 vaultAssets = $.stakedPlUsd.totalAssets();
        uint256 early;
        if (amount != 0) early = amount < vaultAssets ? held * amount / vaultAssets : held;
        return _releaseEarly($, schedule, due, held, early);
    }

    function _releaseEarly(
        MinterStorage storage $,
        YieldVesting.Schedule memory schedule,
        uint256 due,
        uint256 held,
        uint256 early
    ) private returns (uint256) {
        if (early != 0) {
            uint256 kept = held - early;
            schedule.accruing = schedule.accruing * kept / held;
            schedule.vesting = schedule.vesting * kept / held;
            schedule.released = YieldVesting.vested(schedule.vesting, block.timestamp);
        }
        return _sendYield($, schedule, due + held - YieldVesting.held(schedule));
    }

    function _sendYield(MinterStorage storage $, YieldVesting.Schedule memory schedule, uint256 amount)
        private
        returns (uint256)
    {
        $.yieldSchedule = schedule;
        if (amount != 0) {
            $.plUsd.safeTransfer(address($.stakedPlUsd), amount);

            emit YieldReleased(amount);
        }
        return amount;
    }

    function _collectYield(uint256 amount, bytes32 refHash) private returns (MinterStorage storage $) {
        if (amount == 0) revert MinterInvalidAmount();

        $ = _getMinterStorage();
        _consumeRef($, refHash);
        _applyRateLimits(amount);
        $.usdc.safeTransferFrom($.yieldSource, $.yieldDestination, amount);
    }

    function _bookYield(MinterStorage storage $, uint256 amount, bytes32 refHash) private {
        _release($);
        _mintPlUsd($, address(this), amount);
        YieldVesting.Schedule storage schedule = $.yieldSchedule;
        schedule.accruing += amount;

        emit YieldBooked(schedule.epoch, amount, refHash);
    }

    function _unbookFee(MinterStorage storage $, Repayment storage record, uint256 fees) private {
        record.feeUnlocksAt = 0;
        $.pendingFees -= fees;
    }

    function _syncDebt(MinterStorage storage $, uint256 loanId) private {
        IDealTokenFactory($.factory).syncDebt(loanId);
    }

    function _recordCash(MinterStorage storage $, CashReason reason, int256 delta, uint64 valueDate, bytes32 refHash)
        private
    {
        emit CashRecorded(reason, $.nextCashEntryId++, delta, valueDate, refHash);
    }

    function _custodyTotal(MinterStorage storage $) private view returns (uint256 total) {
        address[] storage _custodians = $.custodians;
        IERC20 _usdc = $.usdc;

        for (uint256 i; i < _custodians.length; ++i) {
            try _usdc.balanceOf(_custodians[i]) returns (uint256 balance) {
                total += balance;
            } catch {}
        }
    }

    function _existingWireIn(MinterStorage storage $, uint256 id) private view returns (WireIn storage) {
        if (id >= $.nextWireInId) revert MinterNonExistentWireIn();
        return $.wiresIn[id];
    }

    function _escrowedWireIn(MinterStorage storage $, uint256 id) private view returns (WireIn storage wire) {
        wire = _existingWireIn($, id);
        if (wire.status != WireInStatus.Escrowed) revert MinterWrongWireStatus();
    }

    function _existingWireOut(MinterStorage storage $, uint256 id) private view returns (WireOut storage) {
        if (id >= $.nextWireOutId) revert MinterNonExistentWireOut();
        return $.wiresOut[id];
    }

    function _pendingWireOut(MinterStorage storage $, uint256 id) private view returns (WireOut storage wire) {
        wire = _existingWireOut($, id);
        if (wire.status != WireOutStatus.Pending) revert MinterWrongWireStatus();
    }

    function _existingRamp(MinterStorage storage $, uint256 id) private view returns (Ramp storage) {
        if (id >= $.nextRampId) revert MinterNonExistentRamp();
        return $.ramps[id];
    }

    function _requireCashEntry(MinterStorage storage $, uint256 id) private view {
        if (id >= $.nextCashEntryId) revert MinterNonExistentCashEntry();
    }

    function _existingDisbursement(MinterStorage storage $, uint256 entryId)
        private
        view
        returns (Disbursement storage entry)
    {
        _requireCashEntry($, entryId);
        entry = $.disbursements[entryId];
        if (entry.amount == 0) revert MinterWrongEntry();
    }
}
