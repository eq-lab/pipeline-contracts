// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import {
    ERC721PausableUpgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC721/extensions/ERC721PausableUpgradeable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {StorageSlot} from "@openzeppelin/contracts/utils/StorageSlot.sol";

import {IDealTokenFactory} from "../interfaces/IDealTokenFactory.sol";
import {ILoanRegistry} from "../interfaces/ILoanRegistry.sol";
import {IStakedPipelineUSD} from "../interfaces/IStakedPipelineUSD.sol";
import {IPocket} from "../interfaces/IPocket.sol";

abstract contract LoanRegistryUpgradeable is ERC721PausableUpgradeable, ILoanRegistry {
    using SafeCast for uint256;
    using SafeCast for int256;

    uint256 private constant ONE = 1_000_000;
    uint256 private constant YEAR = 31557600;
    uint256 private constant BPS_ONE = 10_000;
    uint256 private constant REVERSAL_WINDOW = 14 days;

    struct RecordedRepayment {
        uint256 offtakerReceived;
        uint256 seniorPrincipalRepaid;
        uint256 seniorInterest;
        uint256 interestFees;
        uint256 rateSeconds;
    }

    struct RepaymentTotals {
        uint256 offtakerReceived;
        uint256 seniorInterest;
        uint256 interestFees;
    }

    event LoanDrawn(uint256 indexed loanId, string metadataURI);
    event StatusUpdated(uint256 indexed loanId, LoanStatus indexed newStatus);
    event Disbursed(uint256 indexed loanId, uint256 amount, uint256 outstanding);
    event Undisbursed(uint256 indexed loanId, uint256 amount, uint256 outstanding);
    event PaymentRecorded(
        uint256 indexed loanId, uint256 indexed repaymentId, RepaymentData repayment, uint256 outstanding
    );
    event PaymentUnrecorded(
        uint256 indexed loanId, uint256 indexed repaymentId, uint256 outstanding, uint256 interestRestored
    );
    event LoanDefaulted(uint256 indexed loanId, uint256 outstanding, uint256 moved);
    event LoanWrittenDown(
        uint256 indexed loanId, uint256 amount, uint256 outstanding, uint256 burned, uint256 covered, uint256 unabsorbed
    );
    event InterestAdjusted(uint256 indexed loanId, int256 delta, bytes32 reasonHash);
    event InterestSettled(uint256 indexed loanId, uint256 accrued, uint256 paid, uint256 waived);
    event LoanClosed(uint256 indexed loanId, ClosureReason indexed reason);
    event LoanRolledOver(uint256 indexed loanId, uint32 newRate, uint64 newMaturityTimestamp, uint256 newOfftakerPrice);
    event EconomicsAmended(
        uint256 indexed loanId, uint32 newRate, uint64 newMaturityTimestamp, uint256 newOfftakerPrice
    );
    event CapitalWalletSet(address capitalWallet);
    event MaxFeeBpsSet(uint32 maxFeeBps);
    event MaxResidualSet(uint256 maxResidual);
    event DealTokenFactorySet(address dealTokenFactory);

    error LoanRegistryNonExistentLoanId();
    error LoanRegistryAlreadyClosed();
    error LoanRegistryWrongCurrentStatus(LoanStatus currentStatus);
    error LoanRegistryNonTransferrable();
    error LoanRegistryWrongRepaymentData();
    error LoanRegistryNonExistentRepayment();
    error LoanRegistryInterestExceedsMax(uint256 maxInterest);
    error LoanRegistryInvalidTranches();
    error LoanRegistryInvalidMaturityDate();
    error LoanRegistryInvalidOfftakerPrice();
    error LoanRegistryNotMatured();
    error LoanRegistryOfftakerExceedsPrice(uint256 cumulativeOfftakerReceived, uint256 currentOfftakerPrice);
    error LoanRegistryDisbursementExceedsTranche(uint256 disbursed, uint256 originalSeniorTranche);
    error LoanRegistryAmountExceedsOutstanding(uint256 outstanding);
    error LoanRegistryRepaidExceedsDisbursed(uint256 repaidAndWrittenDown, uint256 disbursed);
    error LoanRegistryFeesExceedCap(uint256 feeCap);
    error LoanRegistryRepaymentAlreadyReversed();
    error LoanRegistryCarvedOut();
    error LoanRegistryOutstandingNotZero();
    error LoanRegistryResidualExceedsMax(uint256 residual, uint256 maxResidual);
    error LoanRegistryInvalidClosureReason();
    error LoanRegistryInvalidAmount();
    error LoanRegistryInvalidMaxFeeBps();
    error LoanRegistryNotConfigured();
    error LoanRegistryCounterpartOverreported(uint256 requested, uint256 reported);
    error LoanRegistryZeroAddress();
    error LoanRegistrySameValue();
    error LoanRegistryReversalWindowOpen();

    /// @custom:storage-location erc7201:pipeline.storage.LoanRegistry
    struct LoanRegistryStorage {
        uint256 nextLoanId;
        uint256 maxResidual;
        uint256 outstandingTotal;
        uint256 unabsorbedTotal;
        address capitalWallet;
        IStakedPipelineUSD stakedPlUsd;
        IPocket pocket;
        uint32 maxFeeBps;
        mapping(uint256 loanId => ImmutableLoanData) immutableLoanData;
        mapping(uint256 loanId => MutableLoanData) mutableLoanData;
        mapping(uint256 loanId => RepaymentTotals) repaymentTotals;
        mapping(uint256 loanId => mapping(uint256 repaymentId => RecordedRepayment)) repayments;
        mapping(uint256 loanId => mapping(uint256 repaymentId => bool)) reversedRepayments;
        mapping(uint256 loanId => mapping(uint256 epochId => EconomicsEpoch)) economicsEpochs;
        mapping(uint256 loanId => uint256) lastRepaymentAt;
        mapping(uint256 loanId => mapping(uint256 disbursementId => uint256)) disbursementMarks;
        IDealTokenFactory dealTokenFactory;
    }

    // keccak256(abi.encode(uint256(keccak256("pipeline.storage.LoanRegistry")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant LoanRegistryStorageLocation =
        0x0e83a2630ccddfd2ad45e4ed21bf1275e7a3fac47a3296c919cdc663065e5e00;

    function _getLoanRegistryStorage() private pure returns (LoanRegistryStorage storage $) {
        assembly {
            $.slot := LoanRegistryStorageLocation
        }
    }

    function __LoanRegistry_init(
        string calldata erc721name,
        string calldata erc721symbol,
        address stakedPlUsd_,
        address pocket_
    ) internal onlyInitializing {
        __ERC721_init(erc721name, erc721symbol);
        __LoanRegistry_init_unchained(stakedPlUsd_, pocket_);
    }

    function __LoanRegistry_init_unchained(address stakedPlUsd_, address pocket_) internal onlyInitializing {
        if (stakedPlUsd_ == address(0) || pocket_ == address(0)) revert LoanRegistryZeroAddress();

        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        $.stakedPlUsd = IStakedPipelineUSD(stakedPlUsd_);
        $.pocket = IPocket(pocket_);
    }

    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        _requireOwned(tokenId);
        return _getLoanRegistryStorage().mutableLoanData[tokenId].metadataURI;
    }

    function approve(address, uint256) public pure override {
        revert LoanRegistryNonTransferrable();
    }

    function setApprovalForAll(address, bool) public pure override {
        revert LoanRegistryNonTransferrable();
    }

    function extsload(bytes32 slot) external view returns (bytes32) {
        return StorageSlot.getBytes32Slot(slot).value;
    }

    function immutableLoanData(uint256 loanId) external view returns (ImmutableLoanData memory) {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        _existingLoan($, loanId);
        return $.immutableLoanData[loanId];
    }

    function status(uint256 loanId) external view returns (LoanStatus) {
        return _existingLoan(_getLoanRegistryStorage(), loanId).status;
    }

    function outstanding(uint256 loanId) external view returns (uint256) {
        return _outstanding(_existingLoan(_getLoanRegistryStorage(), loanId));
    }

    function loanMoney(uint256 loanId) external view returns (LoanMoney memory) {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        MutableLoanData storage loan = _existingLoan($, loanId);
        return LoanMoney({
            disbursed: loan.disbursed,
            repaid: loan.repaid,
            writtenDown: loan.writtenDown,
            outstanding: _outstanding(loan),
            accruedInterest: _accruedInterest($, loanId),
            carvedOut: loan.carvedOut
        });
    }

    function _drawLoan(string calldata metadataURI, ImmutableLoanData calldata economics)
        internal
        whenNotPaused
        returns (uint256 loanId)
    {
        if (economics.originalSeniorTranche + economics.originalEquityTranche != economics.originalFacilitySize) {
            revert LoanRegistryInvalidTranches();
        }
        if (economics.originalMaturityDate <= economics.originationDate) revert LoanRegistryInvalidMaturityDate();
        if (economics.originalOfftakerPrice < economics.originalFacilitySize) {
            revert LoanRegistryInvalidOfftakerPrice();
        }

        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        address _capitalWallet = $.capitalWallet;
        if (_capitalWallet == address(0)) revert LoanRegistryNotConfigured();

        loanId = $.nextLoanId;

        $.immutableLoanData[loanId] = economics;

        MutableLoanData storage loan = $.mutableLoanData[loanId];
        loan.currentMaturityTimestamp = economics.originalMaturityDate;
        loan.currentRate = economics.seniorInterestRate;
        loan.currentOfftakerPrice = economics.originalOfftakerPrice;
        loan.metadataURI = metadataURI;

        _mint(_capitalWallet, loanId);

        unchecked {
            ++$.nextLoanId;
        }

        emit LoanDrawn(loanId, metadataURI);
        emit StatusUpdated(loanId, LoanStatus.Approved);
    }

    function _updateMutable(uint256 loanId, LoanStatus newStatus, string calldata metadataURI) internal whenNotPaused {
        MutableLoanData storage loan = _existingLoan(_getLoanRegistryStorage(), loanId);

        LoanStatus currentStatus = loan.status;
        if (currentStatus == LoanStatus.Closed) revert LoanRegistryAlreadyClosed();

        bool allowed = currentStatus == LoanStatus.Approved || currentStatus == LoanStatus.Default
            ? newStatus == currentStatus
            : newStatus == LoanStatus.Performing || newStatus == LoanStatus.WatchList;
        if (!allowed) revert LoanRegistryWrongCurrentStatus(currentStatus);

        loan.metadataURI = metadataURI;

        if (newStatus != currentStatus) {
            loan.status = newStatus;
            emit StatusUpdated(loanId, newStatus);
        }
    }

    function _disburse(uint256 loanId, uint256 amount, uint256 disbursementId) internal whenNotPaused {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        MutableLoanData storage loan = _existingLoan($, loanId);

        if (amount == 0) revert LoanRegistryInvalidAmount();
        _requireStatusRange(loan.status, LoanStatus.Approved, LoanStatus.WatchList);
        if (loan.carvedOut) revert LoanRegistryCarvedOut();

        uint256 disbursed = loan.disbursed + amount;
        uint256 originalSeniorTranche = $.immutableLoanData[loanId].originalSeniorTranche;
        if (disbursed > originalSeniorTranche) {
            revert LoanRegistryDisbursementExceedsTranche(disbursed, originalSeniorTranche);
        }

        bool isFirst = _advanceEpoch($, loanId);

        $.disbursementMarks[loanId][disbursementId] = _openEpoch($, loanId, loan).rateSeconds;
        loan.disbursed = disbursed;
        if (isFirst) loan.status = LoanStatus.Performing;
        $.outstandingTotal += amount;

        emit Disbursed(loanId, amount, _outstanding(loan));
        if (isFirst) emit StatusUpdated(loanId, LoanStatus.Performing);
    }

    function _undisburse(uint256 loanId, uint256 amount, uint256 disbursementId) internal whenNotPaused {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        MutableLoanData storage loan = _existingLoan($, loanId);

        if (amount == 0) revert LoanRegistryInvalidAmount();
        _requireStatusRange(loan.status, LoanStatus.Performing, LoanStatus.WatchList);
        if (loan.carvedOut) revert LoanRegistryCarvedOut();

        uint256 loanOutstanding = _outstanding(loan);
        if (amount > loanOutstanding) revert LoanRegistryAmountExceedsOutstanding(loanOutstanding);

        _advanceEpoch($, loanId);

        EconomicsEpoch storage openEpoch = _openEpoch($, loanId, loan);
        openEpoch.accruedInterest = Math.saturatingSub(
            openEpoch.accruedInterest,
            (openEpoch.rateSeconds - $.disbursementMarks[loanId][disbursementId]) * amount / (YEAR * ONE)
        );
        loan.disbursed -= amount;
        $.outstandingTotal -= amount;

        emit Undisbursed(loanId, amount, loanOutstanding - amount);
    }

    function _recordPayment(uint256 loanId, RepaymentData calldata repayment)
        internal
        whenNotPaused
        returns (uint256 repaymentId, bool toPocket)
    {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        MutableLoanData storage loan = _existingLoan($, loanId);

        _requireStatusRange(loan.status, LoanStatus.Performing, LoanStatus.Default);
        _validateRepayment($, loanId, loan, repayment);
        toPocket = _paysToPocket($, loanId, loan);

        _advanceEpoch($, loanId);

        uint256 rateSeconds;
        if (repayment.seniorPrincipalRepaid != 0) rateSeconds = _openEpoch($, loanId, loan).rateSeconds;
        loan.repaid += repayment.seniorPrincipalRepaid;
        repaymentId = loan.nextRepaymentId;
        unchecked {
            ++loan.nextRepaymentId;
        }
        $.outstandingTotal -= repayment.seniorPrincipalRepaid;
        $.lastRepaymentAt[loanId] = block.timestamp;

        uint256 interestFees = repayment.mgmtFee + repayment.perfFee;
        RepaymentTotals storage totals = $.repaymentTotals[loanId];
        totals.offtakerReceived += repayment.offtakerReceived;
        totals.seniorInterest += repayment.seniorInterest;
        totals.interestFees += interestFees;

        $.repayments[loanId][repaymentId] = RecordedRepayment({
            offtakerReceived: repayment.offtakerReceived,
            seniorPrincipalRepaid: repayment.seniorPrincipalRepaid,
            seniorInterest: repayment.seniorInterest,
            interestFees: interestFees,
            rateSeconds: rateSeconds
        });

        emit PaymentRecorded(loanId, repaymentId, repayment, _outstanding(loan));
    }

    function _unrecordPayment(uint256 loanId, uint256 repaymentId, bool toPocket)
        internal
        whenNotPaused
        returns (uint256 principal, uint256 interest)
    {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        MutableLoanData storage loan = _existingRepayment($, loanId, repaymentId);

        _requireStatusRange(loan.status, LoanStatus.Performing, LoanStatus.Default);
        if ($.reversedRepayments[loanId][repaymentId]) {
            revert LoanRegistryRepaymentAlreadyReversed();
        }

        $.reversedRepayments[loanId][repaymentId] = true;
        RecordedRepayment storage repayment = $.repayments[loanId][repaymentId];

        _advanceEpoch($, loanId);

        principal = repayment.seniorPrincipalRepaid;
        interest = repayment.seniorInterest;
        uint256 interestRestored;
        if (principal != 0) {
            EconomicsEpoch storage openEpoch = _openEpoch($, loanId, loan);
            interestRestored = Math.ceilDiv((openEpoch.rateSeconds - repayment.rateSeconds) * principal, YEAR * ONE);
            openEpoch.accruedInterest += interestRestored;
        }
        loan.repaid -= principal;
        $.outstandingTotal += principal;

        RepaymentTotals storage totals = $.repaymentTotals[loanId];
        totals.offtakerReceived -= repayment.offtakerReceived;
        totals.seniorInterest -= interest;
        totals.interestFees -= repayment.interestFees;

        if (principal != 0 && !toPocket && _paysToPocket($, loanId, loan)) _carveOutReversal($, loanId, principal);

        emit PaymentUnrecorded(loanId, repaymentId, _outstanding(loan), interestRestored);
    }

    function _rollover(uint256 loanId, uint32 newRate, uint64 newMaturityTimestamp, uint256 newOfftakerPrice)
        internal
        whenNotPaused
    {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        MutableLoanData storage loan = _existingLoan($, loanId);

        _requireStatusRange(loan.status, LoanStatus.Performing, LoanStatus.WatchList);
        if (loan.currentMaturityTimestamp > block.timestamp) revert LoanRegistryNotMatured();
        if (newMaturityTimestamp <= block.timestamp) revert LoanRegistryInvalidMaturityDate();

        _setTerms($, loanId, newRate, newMaturityTimestamp, newOfftakerPrice);

        emit LoanRolledOver(loanId, newRate, newMaturityTimestamp, newOfftakerPrice);
    }

    function _amendEconomics(uint256 loanId, uint32 newRate, uint64 newMaturityTimestamp, uint256 newOfftakerPrice)
        internal
        whenNotPaused
    {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        MutableLoanData storage loan = _existingLoan($, loanId);

        if (loan.status == LoanStatus.Closed) revert LoanRegistryAlreadyClosed();
        if (newMaturityTimestamp != loan.currentMaturityTimestamp && newMaturityTimestamp <= block.timestamp) {
            revert LoanRegistryInvalidMaturityDate();
        }

        _setTerms($, loanId, newRate, newMaturityTimestamp, newOfftakerPrice);

        emit EconomicsAmended(loanId, newRate, newMaturityTimestamp, newOfftakerPrice);
    }

    function _setDefault(uint256 loanId) internal whenNotPaused {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        MutableLoanData storage loan = _existingLoan($, loanId);

        _requireStatusRange(loan.status, LoanStatus.Performing, LoanStatus.WatchList);

        uint256 loanOutstanding = _outstanding(loan);
        uint256 amount = _paysToPocket($, loanId, loan) ? $.pocket.uncovered(loanId) : loanOutstanding;

        loan.status = LoanStatus.Default;
        loan.carvedOut = true;

        uint256 moved = _carveOut($, loanId, amount);

        emit StatusUpdated(loanId, LoanStatus.Default);
        emit LoanDefaulted(loanId, loanOutstanding, moved);
    }

    function _writeDown(uint256 loanId, uint256 amount) internal whenNotPaused {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        MutableLoanData storage loan = _existingLoan($, loanId);

        if (loan.status != LoanStatus.Default) revert LoanRegistryWrongCurrentStatus(loan.status);
        if (amount == 0) revert LoanRegistryInvalidAmount();

        uint256 loanOutstanding = _outstanding(loan);
        if (amount > loanOutstanding) revert LoanRegistryAmountExceedsOutstanding(loanOutstanding);

        _advanceEpoch($, loanId);

        (uint256 burned, uint256 covered) = _pocketBurn($, loanId, amount);
        loan.writtenDown += amount;
        $.outstandingTotal -= amount;
        uint256 unabsorbed = amount - burned - covered;
        $.unabsorbedTotal += unabsorbed;

        $.dealTokenFactory.syncDebt(loanId);

        emit LoanWrittenDown(loanId, amount, loanOutstanding - amount, burned, covered, unabsorbed);
    }

    function _adjustInterest(uint256 loanId, int256 delta, bytes32 reasonHash) internal whenNotPaused {
        MutableLoanData storage loan = _existingLoan(_getLoanRegistryStorage(), loanId);

        _requireStatusRange(loan.status, LoanStatus.Performing, LoanStatus.Default);

        loan.interestAdjustment += delta;

        emit InterestAdjusted(loanId, delta, reasonHash);
    }

    function _cure(uint256 loanId) internal whenNotPaused {
        MutableLoanData storage loan = _existingLoan(_getLoanRegistryStorage(), loanId);

        if (loan.status != LoanStatus.Default) revert LoanRegistryWrongCurrentStatus(loan.status);

        loan.status = LoanStatus.WatchList;

        emit StatusUpdated(loanId, LoanStatus.WatchList);
    }

    function _closeLoan(uint256 loanId, ClosureReason reason) internal whenNotPaused {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        MutableLoanData storage loan = _existingLoan($, loanId);

        _requireStatusRange(loan.status, LoanStatus.Approved, LoanStatus.WatchList);

        if (reason == ClosureReason.Cancelled) {
            if (loan.disbursed != 0) revert LoanRegistryOutstandingNotZero();
        } else if (reason == ClosureReason.ScheduledMaturity || reason == ClosureReason.EarlyRepayment) {
            if (_outstanding(loan) != 0) revert LoanRegistryOutstandingNotZero();
            if (block.timestamp < $.lastRepaymentAt[loanId] + REVERSAL_WINDOW) revert LoanRegistryReversalWindowOpen();
        } else {
            revert LoanRegistryInvalidClosureReason();
        }

        uint256 waived = _accruedInterest($, loanId);
        uint256 _maxResidual = $.maxResidual;
        if (waived > _maxResidual) revert LoanRegistryResidualExceedsMax(waived, _maxResidual);

        _close($, loanId, reason, waived);
    }

    function _closeDefaulted(uint256 loanId, ClosureReason reason) internal whenNotPaused {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        MutableLoanData storage loan = _existingLoan($, loanId);

        if (loan.status != LoanStatus.Default) revert LoanRegistryWrongCurrentStatus(loan.status);
        if (reason != ClosureReason.Default && reason != ClosureReason.OtherWriteDown) {
            revert LoanRegistryInvalidClosureReason();
        }
        if (_outstanding(loan) != 0) revert LoanRegistryOutstandingNotZero();
        uint256 lastRepaymentAt = $.lastRepaymentAt[loanId];
        if (lastRepaymentAt != 0 && block.timestamp < lastRepaymentAt + REVERSAL_WINDOW) {
            revert LoanRegistryReversalWindowOpen();
        }

        _close($, loanId, reason, _accruedInterest($, loanId));
    }

    function _setCapitalWallet(address newCapitalWallet) internal {
        if (newCapitalWallet == address(0)) revert LoanRegistryZeroAddress();

        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        if ($.capitalWallet == newCapitalWallet) revert LoanRegistrySameValue();
        $.capitalWallet = newCapitalWallet;

        emit CapitalWalletSet(newCapitalWallet);
    }

    function _setMaxFeeBps(uint32 newMaxFeeBps) internal {
        if (newMaxFeeBps > BPS_ONE) revert LoanRegistryInvalidMaxFeeBps();

        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        if ($.maxFeeBps == newMaxFeeBps) revert LoanRegistrySameValue();
        $.maxFeeBps = newMaxFeeBps;

        emit MaxFeeBpsSet(newMaxFeeBps);
    }

    function _setMaxResidual(uint256 newMaxResidual) internal {
        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        if ($.maxResidual == newMaxResidual) revert LoanRegistrySameValue();
        $.maxResidual = newMaxResidual;

        emit MaxResidualSet(newMaxResidual);
    }

    function _setDealTokenFactory(address newDealTokenFactory) internal {
        if (newDealTokenFactory == address(0)) revert LoanRegistryZeroAddress();

        LoanRegistryStorage storage $ = _getLoanRegistryStorage();
        if (address($.dealTokenFactory) == newDealTokenFactory) revert LoanRegistrySameValue();
        $.dealTokenFactory = IDealTokenFactory(newDealTokenFactory);

        emit DealTokenFactorySet(newDealTokenFactory);
    }

    function _close(LoanRegistryStorage storage $, uint256 loanId, ClosureReason reason, uint256 waived) private {
        RepaymentTotals storage totals = $.repaymentTotals[loanId];
        uint256 paid = totals.seniorInterest + totals.interestFees;

        MutableLoanData storage loan = $.mutableLoanData[loanId];
        loan.status = LoanStatus.Closed;
        loan.closureReason = reason;

        emit StatusUpdated(loanId, LoanStatus.Closed);
        emit InterestSettled(loanId, paid + waived, paid, waived);
        emit LoanClosed(loanId, reason);
    }

    function _carveOut(LoanRegistryStorage storage $, uint256 loanId, uint256 amount) private returns (uint256 moved) {
        moved = $.stakedPlUsd.carveOut(loanId, amount);
        if (moved > amount) revert LoanRegistryCounterpartOverreported(amount, moved);
    }

    function _carveOutReversal(LoanRegistryStorage storage $, uint256 loanId, uint256 principal) private {
        uint256 moved = $.stakedPlUsd.carveOutReversal(loanId, principal);
        if (moved > principal) revert LoanRegistryCounterpartOverreported(principal, moved);
    }

    function _paysToPocket(LoanRegistryStorage storage $, uint256 loanId, MutableLoanData storage loan)
        private
        view
        returns (bool)
    {
        return loan.carvedOut && $.pocket.hasHolders(loanId);
    }

    function _pocketBurn(LoanRegistryStorage storage $, uint256 loanId, uint256 amount)
        private
        returns (uint256 burned, uint256 covered)
    {
        (burned, covered) = $.pocket.burn(loanId, amount);
        if (burned + covered > amount) revert LoanRegistryCounterpartOverreported(amount, burned + covered);
    }

    function _validateRepayment(
        LoanRegistryStorage storage $,
        uint256 loanId,
        MutableLoanData storage loan,
        RepaymentData calldata repayment
    ) private view {
        if (repayment.offtakerReceived == 0) revert LoanRegistryInvalidAmount();

        uint256 fees = repayment.mgmtFee + repayment.perfFee + repayment.oetAlloc;
        if (
            repayment.seniorPrincipalRepaid + repayment.seniorInterest + repayment.equityDistributed + fees
                != repayment.offtakerReceived
        ) {
            revert LoanRegistryWrongRepaymentData();
        }

        uint256 maxSeniorInterest = _accruedInterest($, loanId);
        uint256 grossInterest = repayment.seniorInterest + repayment.mgmtFee + repayment.perfFee;
        if (grossInterest > maxSeniorInterest) revert LoanRegistryInterestExceedsMax(maxSeniorInterest);

        uint256 feeCap = grossInterest * $.maxFeeBps / BPS_ONE;
        if (fees > feeCap) revert LoanRegistryFeesExceedCap(feeCap);

        uint256 repaidAndWrittenDown = loan.repaid + repayment.seniorPrincipalRepaid + loan.writtenDown;
        if (repaidAndWrittenDown > loan.disbursed) {
            revert LoanRegistryRepaidExceedsDisbursed(repaidAndWrittenDown, loan.disbursed);
        }

        uint256 cumulativeOfftakerReceived = $.repaymentTotals[loanId].offtakerReceived + repayment.offtakerReceived;
        uint256 currentOfftakerPrice = loan.currentOfftakerPrice;
        if (cumulativeOfftakerReceived > currentOfftakerPrice) {
            revert LoanRegistryOfftakerExceedsPrice(cumulativeOfftakerReceived, currentOfftakerPrice);
        }
    }

    function _advanceEpoch(LoanRegistryStorage storage $, uint256 loanId) private returns (bool isFirst) {
        MutableLoanData storage loan = $.mutableLoanData[loanId];

        if (loan.nextEconomicsEpochsId == 0) {
            $.economicsEpochs[loanId][0] = EconomicsEpoch({
                accruedInterest: 0,
                effectiveFrom: uint64(block.timestamp),
                maturityDate: loan.currentMaturityTimestamp,
                seniorInterestRate: loan.currentRate,
                rateSeconds: 0
            });
            loan.nextEconomicsEpochsId = 1;
            return true;
        }

        _appendEconomicsEpoch($, loanId, loan.currentMaturityTimestamp, loan.currentRate);
    }

    function _setTerms(
        LoanRegistryStorage storage $,
        uint256 loanId,
        uint32 newRate,
        uint64 newMaturityTimestamp,
        uint256 newOfftakerPrice
    ) private {
        if (
            newOfftakerPrice < $.repaymentTotals[loanId].offtakerReceived
                || newOfftakerPrice < $.immutableLoanData[loanId].originalFacilitySize
        ) {
            revert LoanRegistryInvalidOfftakerPrice();
        }

        MutableLoanData storage loan = $.mutableLoanData[loanId];

        if (loan.nextEconomicsEpochsId != 0) _appendEconomicsEpoch($, loanId, newMaturityTimestamp, newRate);

        loan.currentRate = newRate;
        loan.currentMaturityTimestamp = newMaturityTimestamp;
        loan.currentOfftakerPrice = newOfftakerPrice;
    }

    function _appendEconomicsEpoch(
        LoanRegistryStorage storage $,
        uint256 loanId,
        uint64 maturityDate,
        uint32 seniorInterestRate
    ) private {
        MutableLoanData storage loan = $.mutableLoanData[loanId];
        uint256 economicsEpochId = loan.nextEconomicsEpochsId;
        EconomicsEpoch storage lastEpoch = $.economicsEpochs[loanId][economicsEpochId - 1];

        $.economicsEpochs[loanId][economicsEpochId] = EconomicsEpoch({
            accruedInterest: lastEpoch.accruedInterest + _epochInterest(lastEpoch, _outstanding(loan)),
            effectiveFrom: uint64(block.timestamp),
            maturityDate: maturityDate,
            seniorInterestRate: seniorInterestRate,
            rateSeconds: lastEpoch.rateSeconds + uint96(block.timestamp - lastEpoch.effectiveFrom)
                * lastEpoch.seniorInterestRate
        });

        unchecked {
            loan.nextEconomicsEpochsId = economicsEpochId + 1;
        }
    }

    function _accruedInterest(LoanRegistryStorage storage $, uint256 loanId) private view returns (uint256) {
        MutableLoanData storage loan = $.mutableLoanData[loanId];

        uint256 economicsEpochsCount = loan.nextEconomicsEpochsId;
        if (economicsEpochsCount == 0 || loan.status == LoanStatus.Closed) return 0;

        EconomicsEpoch storage lastEpoch = _openEpoch($, loanId, loan);
        uint256 gross = lastEpoch.accruedInterest + _epochInterest(lastEpoch, _outstanding(loan));

        RepaymentTotals storage totals = $.repaymentTotals[loanId];
        uint256 recorded = totals.seniorInterest + totals.interestFees;

        int256 net = gross.toInt256() - recorded.toInt256() + loan.interestAdjustment;
        return net > 0 ? net.toUint256() : 0;
    }

    function _epochInterest(EconomicsEpoch storage epoch, uint256 principal) private view returns (uint256) {
        return Math.ceilDiv((block.timestamp - epoch.effectiveFrom) * epoch.seniorInterestRate * principal, YEAR * ONE);
    }

    function _openEpoch(LoanRegistryStorage storage $, uint256 loanId, MutableLoanData storage loan)
        private
        view
        returns (EconomicsEpoch storage)
    {
        return $.economicsEpochs[loanId][loan.nextEconomicsEpochsId - 1];
    }

    function _outstanding(MutableLoanData storage loan) private view returns (uint256) {
        return loan.disbursed - loan.repaid - loan.writtenDown;
    }

    function _existingLoan(LoanRegistryStorage storage $, uint256 loanId)
        private
        view
        returns (MutableLoanData storage)
    {
        if (loanId >= $.nextLoanId) revert LoanRegistryNonExistentLoanId();
        return $.mutableLoanData[loanId];
    }

    function _existingRepayment(LoanRegistryStorage storage $, uint256 loanId, uint256 repaymentId)
        private
        view
        returns (MutableLoanData storage loan)
    {
        loan = _existingLoan($, loanId);
        if (repaymentId >= loan.nextRepaymentId) revert LoanRegistryNonExistentRepayment();
    }

    function _requireStatusRange(LoanStatus currentStatus, LoanStatus min, LoanStatus max) private pure {
        if (currentStatus < min || currentStatus > max) {
            revert LoanRegistryWrongCurrentStatus(currentStatus);
        }
    }

    function _update(address to, uint256 tokenId, address auth) internal virtual override returns (address from) {
        from = super._update(to, tokenId, auth);
        if (from != address(0)) revert LoanRegistryNonTransferrable();
    }
}
