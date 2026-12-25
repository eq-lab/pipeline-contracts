// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

import {IERC20Managed} from "../interfaces/IERC20Managed.sol";
import {ILoanRegistry} from "../interfaces/ILoanRegistry.sol";
import {IPocket} from "../interfaces/IPocket.sol";
import {IStakedPipelineUSD} from "../interfaces/IStakedPipelineUSD.sol";

abstract contract PocketUpgradeable is PausableUpgradeable, IPocket {
    using SafeERC20 for IERC20Managed;
    using EnumerableSet for EnumerableSet.UintSet;

    uint256 internal constant RELEASE_DELAY = 14 days;

    struct PocketData {
        uint256 snapshotBlock;
        uint256 supplyAtSnapshot;
        uint256 held;
        uint256 reserved;
        uint256 releasedTotal;
        uint256 releasedPrincipal;
        uint256 burnedTotal;
        uint256 claimedTotal;
    }

    struct ReversalPocket {
        uint256 pocketId;
        uint256 outstanding;
    }

    struct Recovery {
        uint128 index;
        uint64 unlocksAt;
        uint256 principal;
        uint256 released;
        uint256 interest;
    }

    struct CarvedOutLoan {
        uint256 loanId;
        uint256 snapshotBlock;
        uint256 held;
    }

    struct Uncovered {
        uint256 loanId;
        uint256 snapshotBlock;
        uint256 amount;
        bool closed;
    }

    event PocketOpened(uint256 indexed loanId, uint256 amount, uint256 snapshotBlock, uint256 supplyAtSnapshot);
    event ReversalPocketOpened(uint256 indexed loanId, uint256 indexed pocketId);
    event TopUpPocketOpened(uint256 indexed loanId, uint256 indexed pocketId);
    event Released(
        uint256 indexed loanId, uint256 principal, uint256 freed, uint256 released, uint256 reserved, uint256 interest
    );
    event Settled(uint256 indexed loanId, uint256 released, uint256 reserved);
    event Unreleased(
        uint256 indexed loanId,
        uint256 principal,
        uint256 restored,
        uint256 released,
        uint256 reserved,
        uint256 interest
    );
    event Burned(uint256 indexed loanId, uint256 amount, uint256 burned, uint256 covered);
    event Covered(uint256 indexed loanId, bool hasForLoan, uint256 forLoan, uint256 burned);
    event Claimed(uint256 indexed loanId, address indexed holder, uint256 paid);
    event LoanRegistrySet(address loanRegistry);

    error PocketNotOpened(uint256 loanId);
    error PocketExceedsReversible(uint256 loanId);
    error PocketNoHolders(uint256 loanId);
    error PocketZeroAddress();
    error PocketSameValue();

    /// @custom:storage-location erc7201:pipeline.storage.Pocket
    struct PocketStorage {
        IStakedPipelineUSD stakedPlUsd;
        IERC20Managed plUsd;
        mapping(uint256 loanId => PocketData) pockets;
        mapping(uint256 loanId => mapping(address holder => uint256)) claimed;
        EnumerableSet.UintSet holding;
        EnumerableSet.UintSet carvedOut;
        ILoanRegistry loanRegistry;
        mapping(uint256 loanId => uint256[]) reversalOutstanding;
        mapping(uint256 loanId => Recovery[]) recoveries;
    }

    // keccak256(abi.encode(uint256(keccak256("pipeline.storage.Pocket")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant PocketStorageLocation = 0x076a71cb58b3ba44afabe19dbe5f831a3db6c316a6c194e7d48b72a0ce901900;

    function _getPocketStorage() private pure returns (PocketStorage storage $) {
        assembly {
            $.slot := PocketStorageLocation
        }
    }

    function __Pocket_init(address _stakedPlUsd) internal onlyInitializing {
        __Pocket_init_unchained(_stakedPlUsd);
    }

    function __Pocket_init_unchained(address _stakedPlUsd) internal onlyInitializing {
        PocketStorage storage $ = _getPocketStorage();
        $.stakedPlUsd = IStakedPipelineUSD(_stakedPlUsd);
        $.plUsd = IERC20Managed(IERC4626(_stakedPlUsd).asset());
    }

    function claim(uint256 loanId, address holder) external whenNotPaused returns (uint256 paid) {
        if (holder == address(0)) holder = msg.sender;

        PocketStorage storage $ = _getPocketStorage();
        PocketData storage pocketData = _openedPocket($, loanId);

        paid = _claimable($, pocketData, loanId, holder);
        if (paid != 0) {
            $.claimed[loanId][holder] += paid;
            pocketData.claimedTotal += paid;
            $.plUsd.safeTransfer(holder, paid);
        }

        emit Claimed(loanId, holder, paid);
    }

    function settle(uint256 loanId) external returns (uint256 released) {
        PocketStorage storage $ = _getPocketStorage();
        PocketData storage pocketData = _openedPocket($, loanId);

        Uncovered[] memory _uncovered = _uncoveredFrom($, pocketData.snapshotBlock, true);
        for (uint256 i; i < _uncovered.length; ++i) {
            if (_uncovered[i].closed) $.carvedOut.remove(_uncovered[i].loanId);
        }

        released = pocketData.releasedPrincipal;
        _settleHolding($);
        released = pocketData.releasedPrincipal - released;
    }

    function claimable(uint256 loanId, address holder) external view returns (uint256) {
        PocketStorage storage $ = _getPocketStorage();
        return _claimable($, _openedPocket($, loanId), loanId, holder);
    }

    function releasable(uint256 loanId) external view returns (uint256) {
        PocketStorage storage $ = _getPocketStorage();
        return _releasable($, _openedPocket($, loanId), loanId);
    }

    function exposure(uint256 loanId) external view returns (uint256) {
        PocketStorage storage $ = _getPocketStorage();
        PocketData storage pocketData = _openedPocket($, loanId);
        return pocketData.reserved - _releasable($, pocketData, loanId);
    }

    function claimed(uint256 loanId, address holder) external view returns (uint256) {
        return _getPocketStorage().claimed[loanId][holder];
    }

    function pocket(uint256 loanId) external view returns (PocketData memory) {
        PocketStorage storage $ = _getPocketStorage();
        return _openedPocket($, loanId);
    }

    function hasHolders(uint256 loanId) external view returns (bool) {
        return _openedPocket(_getPocketStorage(), loanId).supplyAtSnapshot != 0;
    }

    function uncovered(uint256 loanId) external view returns (uint256 total) {
        PocketStorage storage $ = _getPocketStorage();
        for (uint256 i; i <= $.reversalOutstanding[loanId].length; ++i) {
            total += _gap($, loanId, i);
        }
    }

    function holding() external view returns (uint256[] memory) {
        return _getPocketStorage().holding.values();
    }

    function carvedOut() external view returns (CarvedOutLoan[] memory loans) {
        PocketStorage storage $ = _getPocketStorage();
        uint256[] memory loanIds = $.carvedOut.values();
        loans = new CarvedOutLoan[](loanIds.length);
        for (uint256 i; i < loanIds.length; ++i) {
            PocketData storage pocketData = $.pockets[loanIds[i]];
            loans[i] = CarvedOutLoan(loanIds[i], pocketData.snapshotBlock, pocketData.held);
        }
    }

    function reversalPockets(uint256 loanId) external view returns (ReversalPocket[] memory reversals) {
        uint256[] storage outstandings = _getPocketStorage().reversalOutstanding[loanId];
        reversals = new ReversalPocket[](outstandings.length);
        for (uint256 i; i < outstandings.length; ++i) {
            reversals[i] = ReversalPocket({pocketId: _pocketId(loanId, i + 1), outstanding: outstandings[i]});
        }
    }

    function lockedRecoveries(uint256 loanId) external view returns (Recovery[] memory locked) {
        Recovery[] storage recoveries = _getPocketStorage().recoveries[loanId];
        uint256 first = _firstLocked(recoveries);
        locked = new Recovery[](recoveries.length - first);
        for (uint256 i; i < locked.length; ++i) {
            locked[i] = recoveries[first + i];
        }
    }

    function stakedPlUsd() external view returns (address) {
        return address(_getPocketStorage().stakedPlUsd);
    }

    function plUsd() external view returns (address) {
        return address(_getPocketStorage().plUsd);
    }

    function loanRegistry() external view returns (address) {
        return address(_getPocketStorage().loanRegistry);
    }

    function _setLoanRegistry(address newLoanRegistry) internal {
        if (newLoanRegistry == address(0)) revert PocketZeroAddress();

        PocketStorage storage $ = _getPocketStorage();
        if (address($.loanRegistry) == newLoanRegistry) revert PocketSameValue();
        $.loanRegistry = ILoanRegistry(newLoanRegistry);

        emit LoanRegistrySet(newLoanRegistry);
    }

    function _open(uint256 loanId, uint256 amount, uint256 snapshotBlock, uint256 supplyAtSnapshot) internal {
        PocketStorage storage $ = _getPocketStorage();
        _settleHolding($);
        if ($.pockets[loanId].supplyAtSnapshot == 0) {
            _openPocket($, loanId, amount, snapshotBlock, supplyAtSnapshot);
            return;
        }
        if (amount == 0) return;

        uint256[] storage reversals = $.reversalOutstanding[loanId];
        uint256 left = amount - Math.min(amount, _gap($, loanId, 0));
        for (uint256 i = 1; i <= reversals.length && left != 0; ++i) {
            uint256 taken = Math.min(left, _gap($, loanId, i));
            reversals[i - 1] -= taken;
            left -= taken;
        }
        uint256 pocketId = _addPocket($, loanId, amount, snapshotBlock, supplyAtSnapshot);
        emit TopUpPocketOpened(loanId, pocketId);
    }

    function _openReversal(
        uint256 loanId,
        uint256 principal,
        uint256 amount,
        uint256 snapshotBlock,
        uint256 supplyAtSnapshot
    ) internal {
        PocketStorage storage $ = _getPocketStorage();
        if (_openedPocket($, loanId).supplyAtSnapshot == 0) revert PocketNoHolders(loanId);

        if (amount != 0) {
            uint256 pocketId = _addPocket($, loanId, amount, snapshotBlock, supplyAtSnapshot);
            emit ReversalPocketOpened(loanId, pocketId);
        }
        if (amount < principal) {
            _relock($.recoveries[loanId]);
            _refill($, loanId, principal - amount);
        }
    }

    function _release(uint256 loanId, uint256 principal, uint256 interest) internal returns (uint256 freed) {
        PocketStorage storage $ = _getPocketStorage();
        if (_openedPocket($, loanId).supplyAtSnapshot == 0) revert PocketNoHolders(loanId);

        uint256[] storage reversals = $.reversalOutstanding[loanId];
        uint256 count = reversals.length;
        uint256[] memory amounts = new uint256[](count + 1);
        uint256 left = principal;
        if (count != 0) {
            uint256 outstanding = $.loanRegistry.outstanding(loanId) + principal - _sum(reversals);
            amounts[0] = Math.min(left, outstanding - $.pockets[loanId].held);
            left -= amounts[0];
            _pushRecovery($, loanId, 0, amounts[0], 0);
        }
        for (uint256 i = 1; i <= count && left != 0; ++i) {
            uint256 amount = Math.min(left, reversals[i - 1] - $.pockets[_pocketId(loanId, i)].held);
            amounts[i] = amount;
            reversals[i - 1] -= amount;
            left -= amount;
            _pushRecovery($, loanId, i, amount, 0);
        }
        for (uint256 i = count; i != 0 && left != 0; --i) {
            uint256 amount = Math.min(left, reversals[i - 1]);
            amounts[i] += amount;
            reversals[i - 1] -= amount;
            left -= amount;
            _pushRecovery($, loanId, i, amount, 0);
        }
        amounts[0] += left;
        _pushRecovery($, loanId, 0, left, interest);

        for (uint256 i = count; i != 0; --i) {
            if (amounts[i] != 0) freed += _releasePocket($, _pocketId(loanId, i), amounts[i], 0);
        }
        freed += _releasePocket($, loanId, amounts[0], interest);
    }

    function _unrelease(uint256 loanId, uint256 principal, uint256 interest) internal {
        PocketStorage storage $ = _getPocketStorage();
        _openedPocket($, loanId);
        if (principal + interest == 0) return;

        Recovery[] storage recoveries = $.recoveries[loanId];
        _relock(recoveries);

        uint256 count = $.reversalOutstanding[loanId].length;
        uint256[] memory amounts = new uint256[](count + 1);
        uint256 left = principal;
        uint256 first = _firstLocked(recoveries);
        for (uint256 i = recoveries.length; i != first && left != 0; --i) {
            Recovery storage recovery = recoveries[i - 1];
            uint256 amount = Math.min(left, recovery.principal);
            recovery.principal -= amount;
            amounts[recovery.index] += amount;
            left -= amount;
        }
        if (left != 0) revert PocketExceedsReversible(loanId);

        for (uint256 i = count; i != 0; --i) {
            if (amounts[i] != 0) left += amounts[i] - _unreleasePocket($, loanId, i, amounts[i], 0);
        }
        if (amounts[0] + interest != 0) left += amounts[0] - _unreleasePocket($, loanId, 0, amounts[0], interest);
        _refill($, loanId, left);
    }

    function _burnHeld(uint256 loanId, uint256 amount) internal returns (uint256 burned, uint256 covered) {
        PocketStorage storage $ = _getPocketStorage();
        _openedPocket($, loanId);
        _settleHolding($);

        uint256[] storage reversals = $.reversalOutstanding[loanId];
        uint256 count = reversals.length;
        if (count == 0) return _burnPocket($, loanId, amount);

        uint256 share0 = $.loanRegistry.outstanding(loanId) - _sum(reversals);
        uint256[] memory shares = new uint256[](count + 1);
        uint256 left = amount;
        for (uint256 pass; pass < 2 && left != 0; ++pass) {
            for (uint256 i; i <= count && left != 0; ++i) {
                uint256 pocketOutstanding = i == 0 ? share0 : reversals[i - 1];
                uint256 share = Math.min(left, pocketOutstanding - shares[i]);
                if (pass == 0) {
                    PocketData storage pocketData = $.pockets[_pocketId(loanId, i)];
                    share = Math.min(share, pocketData.held + pocketData.reserved);
                }
                shares[i] += share;
                left -= share;
            }
        }

        for (uint256 i; i <= count; ++i) {
            if (shares[i] == 0) continue;

            if (i != 0) reversals[i - 1] -= shares[i];
            (uint256 shareBurned, uint256 shareCovered) = _burnPocket($, _pocketId(loanId, i), shares[i]);
            burned += shareBurned;
            covered += shareCovered;
        }
    }

    function _cover(uint256 amount) internal returns (uint256) {
        PocketStorage storage $ = _getPocketStorage();
        if (amount != 0) _settleHolding($);
        return _coverFrom($, amount, block.number, false, 0);
    }

    function _openPocket(
        PocketStorage storage $,
        uint256 pocketId,
        uint256 amount,
        uint256 snapshotBlock,
        uint256 supplyAtSnapshot
    ) private {
        if (supplyAtSnapshot == 0 && amount != 0) revert PocketNoHolders(pocketId);

        PocketData storage pocketData = $.pockets[pocketId];
        pocketData.snapshotBlock = snapshotBlock;
        pocketData.supplyAtSnapshot = supplyAtSnapshot;
        pocketData.held = amount;
        _syncHolding($, pocketData, pocketId);
        $.carvedOut.add(pocketId);

        emit PocketOpened(pocketId, amount, snapshotBlock, supplyAtSnapshot);
    }

    function _addPocket(
        PocketStorage storage $,
        uint256 loanId,
        uint256 amount,
        uint256 snapshotBlock,
        uint256 supplyAtSnapshot
    ) private returns (uint256 pocketId) {
        uint256[] storage reversals = $.reversalOutstanding[loanId];
        reversals.push(amount);
        pocketId = _pocketId(loanId, reversals.length);
        _openPocket($, pocketId, amount, snapshotBlock, supplyAtSnapshot);
    }

    function _releasePocket(PocketStorage storage $, uint256 pocketId, uint256 principal, uint256 interest)
        private
        returns (uint256 freed)
    {
        PocketData storage pocketData = $.pockets[pocketId];

        uint256 held = pocketData.held;
        uint256 pocketOutstanding = _outstandingOf($, pocketId);
        if (held > pocketOutstanding) freed = Math.min(principal, held - pocketOutstanding);
        pocketData.held = held - freed;
        pocketData.reserved += freed;
        pocketData.releasedTotal += interest;

        uint256 released = _releasable($, pocketData, pocketId);
        _releaseReserved($, pocketData, pocketId, released);
        _syncHolding($, pocketData, pocketId);

        emit Released(pocketId, principal, freed, released, pocketData.reserved, interest);
    }

    function _unreleasePocket(
        PocketStorage storage $,
        uint256 loanId,
        uint256 index,
        uint256 principal,
        uint256 interest
    ) private returns (uint256 restored) {
        uint256 pocketId = _pocketId(loanId, index);
        PocketData storage pocketData = $.pockets[pocketId];
        uint256 locked = _takeLocked($, pocketId, interest);

        uint256 repaid = pocketData.reserved + locked;
        restored = Math.min(principal, repaid);
        pocketData.held += restored;
        if (index != 0) $.reversalOutstanding[loanId][index - 1] += restored;
        pocketData.reserved = repaid - restored;
        pocketData.releasedTotal -= locked + interest;
        pocketData.releasedPrincipal -= locked;
        _syncHolding($, pocketData, pocketId);

        uint256 released = _releasable($, pocketData, pocketId);
        _releaseReserved($, pocketData, pocketId, released);
        _syncHolding($, pocketData, pocketId);

        if (interest != 0) _burnPlUsd($, interest);

        emit Unreleased(pocketId, principal, restored, released, pocketData.reserved, interest);
    }

    function _refill(PocketStorage storage $, uint256 loanId, uint256 principal) private {
        uint256 count = $.reversalOutstanding[loanId].length;
        for (uint256 i; i <= count && principal != 0; ++i) {
            uint256 index = i == 0 ? 0 : count + 1 - i;
            uint256 pocketId = _pocketId(loanId, index);
            if ($.pockets[pocketId].reserved + _locked($, pocketId) == 0) continue;

            principal -= _unreleasePocket($, loanId, index, principal, 0);
        }
    }

    function _burnPocket(PocketStorage storage $, uint256 pocketId, uint256 amount)
        private
        returns (uint256 burned, uint256 covered)
    {
        PocketData storage pocketData = $.pockets[pocketId];

        uint256 held = pocketData.held;
        uint256 fromHeld = Math.min(amount, held);
        uint256 fromReserved = Math.min(amount - fromHeld, pocketData.reserved);
        burned = fromHeld + fromReserved;
        pocketData.held = held - fromHeld;
        pocketData.reserved -= fromReserved;
        pocketData.burnedTotal += burned;
        _syncHolding($, pocketData, pocketId);

        if (burned != 0) _burnPlUsd($, burned);
        covered = _coverFrom($, amount - burned, pocketData.snapshotBlock, true, pocketId);

        emit Burned(pocketId, amount, burned, covered);
    }

    function _pushRecovery(PocketStorage storage $, uint256 loanId, uint256 index, uint256 principal, uint256 interest)
        private
    {
        if (principal + interest == 0) return;

        $.recoveries[loanId].push(
            Recovery({
                index: uint128(index),
                unlocksAt: uint64(block.timestamp + RELEASE_DELAY),
                principal: principal,
                released: 0,
                interest: interest
            })
        );
    }

    function _relock(Recovery[] storage recoveries) private {
        uint256 count = recoveries.length;
        if (count == 0) return;

        uint64 unlocksAt = recoveries[count - 1].unlocksAt;
        for (uint256 i = _firstLocked(recoveries); i < count; ++i) {
            recoveries[i].unlocksAt = unlocksAt;
        }
    }

    function _takeLocked(PocketStorage storage $, uint256 pocketId, uint256 interest)
        private
        returns (uint256 principal)
    {
        Recovery[] storage recoveries = $.recoveries[uint128(pocketId)];
        uint256 first = _firstLocked(recoveries);
        for (uint256 i = recoveries.length; i != first; --i) {
            Recovery storage recovery = recoveries[i - 1];
            if (recovery.index != pocketId >> 128) continue;

            principal += recovery.released;
            recovery.released = 0;

            uint256 amount = Math.min(interest, recovery.interest);
            recovery.interest -= amount;
            interest -= amount;
        }
        if (interest != 0) revert PocketExceedsReversible(pocketId);
    }

    function _settleHolding(PocketStorage storage $) private {
        uint256[] memory loanIds = $.holding.values();
        uint256[] memory left = _releasables($, loanIds);
        for (uint256 i; i < loanIds.length; ++i) {
            if (left[i] != 0) _settle($, $.pockets[loanIds[i]], loanIds[i], left[i]);
        }
    }

    function _settle(PocketStorage storage $, PocketData storage pocketData, uint256 loanId, uint256 released) private {
        _releaseReserved($, pocketData, loanId, released);
        _syncHolding($, pocketData, loanId);

        emit Settled(loanId, released, pocketData.reserved);
    }

    function _coverFrom(PocketStorage storage $, uint256 amount, uint256 bound, bool hasForLoan, uint256 forLoan)
        private
        returns (uint256 covered)
    {
        if (amount == 0) return 0;

        uint256[] memory loanIds = $.holding.values();
        uint256 coverableLeft;
        for (uint256 i; i < loanIds.length; ++i) {
            PocketData storage pocketData = $.pockets[loanIds[i]];
            if (pocketData.snapshotBlock <= bound) coverableLeft += pocketData.held + pocketData.reserved;
        }

        covered = Math.min(amount, coverableLeft);
        if (covered == 0) return 0;

        uint256 toBurn = covered;
        for (uint256 i; i < loanIds.length; ++i) {
            uint256 loanId = loanIds[i];
            PocketData storage pocketData = $.pockets[loanId];
            if (pocketData.snapshotBlock > bound) continue;

            uint256 reserved = pocketData.reserved;
            uint256 coverable = pocketData.held + reserved;
            uint256 share = Math.mulDiv(toBurn, coverable, coverableLeft);
            coverableLeft -= coverable;
            toBurn -= share;
            if (share == 0) continue;

            uint256 fromReserved = Math.min(share, reserved);
            pocketData.reserved = reserved - fromReserved;
            pocketData.held -= share - fromReserved;
            pocketData.burnedTotal += share;
            _syncHolding($, pocketData, loanId);

            emit Covered(loanId, hasForLoan, forLoan, share);
        }

        _burnPlUsd($, covered);
    }

    function _releaseReserved(PocketStorage storage $, PocketData storage pocketData, uint256 pocketId, uint256 amount)
        private
    {
        if (amount == 0) return;

        pocketData.reserved -= amount;
        pocketData.releasedTotal += amount;
        pocketData.releasedPrincipal += amount;

        Recovery[] storage recoveries = $.recoveries[uint128(pocketId)];
        uint256 first = _firstLocked(recoveries);
        for (uint256 i = recoveries.length; i != first; --i) {
            if (recoveries[i - 1].index == pocketId >> 128) {
                recoveries[i - 1].released += amount;
                return;
            }
        }
    }

    function _syncHolding(PocketStorage storage $, PocketData storage pocketData, uint256 loanId) private {
        if (pocketData.held + pocketData.reserved != 0) $.holding.add(loanId);
        else $.holding.remove(loanId);
    }

    function _releasable(PocketStorage storage $, PocketData storage pocketData, uint256 loanId)
        private
        view
        returns (uint256 released)
    {
        if (pocketData.reserved == 0) return 0;

        uint256[] memory loanIds = $.holding.values();
        uint256[] memory left = _releasables($, loanIds);
        for (uint256 i; i < loanIds.length; ++i) {
            if (loanIds[i] == loanId) released = left[i];
        }
    }

    function _releasables(PocketStorage storage $, uint256[] memory loanIds)
        private
        view
        returns (uint256[] memory left)
    {
        left = new uint256[](loanIds.length);
        uint256 from = type(uint256).max;
        for (uint256 i; i < loanIds.length; ++i) {
            PocketData storage pocketData = $.pockets[loanIds[i]];
            left[i] = pocketData.reserved;
            if (left[i] != 0) from = Math.min(from, pocketData.snapshotBlock);
        }
        if (from == type(uint256).max) return left;

        Uncovered[] memory _uncovered = _uncoveredFrom($, from, false);
        for (uint256 i; i < _uncovered.length; ++i) {
            for (uint256 j = i + 1; j < _uncovered.length; ++j) {
                if (_uncovered[j].snapshotBlock < _uncovered[i].snapshotBlock) {
                    (_uncovered[i], _uncovered[j]) = (_uncovered[j], _uncovered[i]);
                }
            }

            Uncovered memory gap = _uncovered[i];
            uint256 total;
            for (uint256 k; k < loanIds.length; ++k) {
                if (_keepsBackFor($, loanIds[k], gap)) total += left[k];
            }
            uint256 amount = Math.min(gap.amount, total);
            for (uint256 k; amount != 0; ++k) {
                if (!_keepsBackFor($, loanIds[k], gap)) continue;

                uint256 share = Math.mulDiv(amount, left[k], total);
                total -= left[k];
                amount -= share;
                left[k] -= share;
            }
        }
    }

    function _uncoveredFrom(PocketStorage storage $, uint256 from, bool readClosed)
        private
        view
        returns (Uncovered[] memory _uncovered)
    {
        uint256[] memory pocketIds = $.carvedOut.values();
        _uncovered = new Uncovered[](pocketIds.length);
        for (uint256 i; i < pocketIds.length; ++i) {
            uint256 pocketId = pocketIds[i];
            PocketData storage pocketData = $.pockets[pocketId];
            uint256 snapshotBlock = pocketData.snapshotBlock;
            if (snapshotBlock < from) continue;

            uint256 pocketOutstanding = _outstandingOf($, pocketId);
            uint256 held = pocketData.held;
            _uncovered[i] = Uncovered({
                loanId: pocketId,
                snapshotBlock: snapshotBlock,
                amount: pocketOutstanding > held ? pocketOutstanding - held : 0,
                closed: readClosed && pocketOutstanding == 0
                    && $.loanRegistry.status(uint128(pocketId)) == ILoanRegistry.LoanStatus.Closed
            });
        }
    }

    function _keepsBackFor(PocketStorage storage $, uint256 loanId, Uncovered memory gap) private view returns (bool) {
        return loanId != gap.loanId && $.pockets[loanId].snapshotBlock <= gap.snapshotBlock;
    }

    function _outstandingOf(PocketStorage storage $, uint256 pocketId) private view returns (uint256) {
        uint256 loanId = uint128(pocketId);
        uint256[] storage reversals = $.reversalOutstanding[loanId];
        uint256 index = pocketId >> 128;
        if (index != 0) return reversals[index - 1];
        return $.loanRegistry.outstanding(loanId) - _sum(reversals);
    }

    function _gap(PocketStorage storage $, uint256 loanId, uint256 index) private view returns (uint256) {
        uint256 pocketId = _pocketId(loanId, index);
        uint256 pocketOutstanding = _outstandingOf($, pocketId);
        uint256 held = $.pockets[pocketId].held;
        return pocketOutstanding > held ? pocketOutstanding - held : 0;
    }

    function _sum(uint256[] storage values) private view returns (uint256 total) {
        for (uint256 i; i < values.length; ++i) {
            total += values[i];
        }
    }

    function _pocketId(uint256 loanId, uint256 index) private pure returns (uint256) {
        return index << 128 | loanId;
    }

    function _firstLocked(Recovery[] storage recoveries) private view returns (uint256 first) {
        first = recoveries.length;
        while (first != 0 && recoveries[first - 1].unlocksAt > block.timestamp) --first;
    }

    function _locked(PocketStorage storage $, uint256 pocketId) private view returns (uint256 total) {
        Recovery[] storage recoveries = $.recoveries[uint128(pocketId)];
        for (uint256 i = _firstLocked(recoveries); i < recoveries.length; ++i) {
            Recovery storage recovery = recoveries[i];
            if (recovery.index == pocketId >> 128) total += recovery.released + recovery.interest;
        }
    }

    function _claimable(PocketStorage storage $, PocketData storage pocketData, uint256 loanId, address holder)
        private
        view
        returns (uint256)
    {
        uint256 supplyAtSnapshot = pocketData.supplyAtSnapshot;
        if (supplyAtSnapshot == 0) return 0;

        uint256 entitled = Math.mulDiv(
            pocketData.releasedTotal - _locked($, loanId),
            $.stakedPlUsd.balanceAt(holder, pocketData.snapshotBlock),
            supplyAtSnapshot
        );
        uint256 alreadyClaimed = $.claimed[loanId][holder];
        return entitled > alreadyClaimed ? entitled - alreadyClaimed : 0;
    }

    function _openedPocket(PocketStorage storage $, uint256 loanId)
        private
        view
        returns (PocketData storage pocketData)
    {
        pocketData = $.pockets[loanId];
        if (pocketData.snapshotBlock == 0) revert PocketNotOpened(loanId);
    }

    function _burnPlUsd(PocketStorage storage $, uint256 amount) private {
        $.plUsd.burn(amount);
    }
}
