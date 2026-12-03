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

    error PocketAlreadyOpened(uint256 loanId);
    error PocketNotOpened(uint256 loanId);
    error PocketAlreadyClaimed(uint256 loanId);
    error PocketExceedsReleased(uint256 loanId);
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

    function claim(uint256 loanId) external whenNotPaused returns (uint256 paid) {
        PocketStorage storage $ = _getPocketStorage();
        PocketData storage pocketData = _openedPocket($, loanId);

        paid = _claimable($, pocketData, loanId, msg.sender);
        if (paid != 0) {
            $.claimed[loanId][msg.sender] += paid;
            pocketData.claimedTotal += paid;
            $.plUsd.safeTransfer(msg.sender, paid);
        }

        emit Claimed(loanId, msg.sender, paid);
    }

    function settle(uint256 loanId) external returns (uint256 released) {
        PocketStorage storage $ = _getPocketStorage();
        PocketData storage pocketData = _openedPocket($, loanId);
        uint256 snapshotBlock = pocketData.snapshotBlock;

        Uncovered[] memory uncovered = _uncoveredFrom($, snapshotBlock, true);
        for (uint256 i; i < uncovered.length; ++i) {
            if (uncovered[i].closed) $.carvedOut.remove(uncovered[i].loanId);
        }

        uint256 reserved = pocketData.reserved;
        uint256 loanExposure = _exposureIn(uncovered, loanId, snapshotBlock);
        if (reserved > loanExposure) {
            released = reserved - loanExposure;
            _settle($, pocketData, loanId, released);
        }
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
        return _exposureOf($, loanId, _openedPocket($, loanId).snapshotBlock);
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
        PocketData storage pocketData = $.pockets[loanId];
        if (pocketData.supplyAtSnapshot != 0) revert PocketAlreadyOpened(loanId);
        if (supplyAtSnapshot == 0 && amount != 0) revert PocketNoHolders(loanId);

        pocketData.snapshotBlock = snapshotBlock;
        pocketData.supplyAtSnapshot = supplyAtSnapshot;
        pocketData.held = amount;
        _syncHolding($, pocketData, loanId);
        $.carvedOut.add(loanId);

        emit PocketOpened(loanId, amount, snapshotBlock, supplyAtSnapshot);
    }

    function _release(uint256 loanId, uint256 principal, uint256 interest) internal returns (uint256 freed) {
        PocketStorage storage $ = _getPocketStorage();
        PocketData storage pocketData = _openedPocket($, loanId);
        if (pocketData.supplyAtSnapshot == 0) revert PocketNoHolders(loanId);

        uint256 held = pocketData.held;
        uint256 loanOutstanding = $.loanRegistry.outstanding(loanId);
        if (held > loanOutstanding) freed = Math.min(principal, held - loanOutstanding);
        pocketData.held = held - freed;
        pocketData.reserved += freed;
        pocketData.releasedTotal += interest;

        uint256 released = _releasable($, pocketData, loanId);
        _releaseReserved(pocketData, released);
        _syncHolding($, pocketData, loanId);

        emit Released(loanId, principal, freed, released, pocketData.reserved, interest);
    }

    function _unrelease(uint256 loanId, uint256 principal, uint256 interest) internal {
        PocketStorage storage $ = _getPocketStorage();
        PocketData storage pocketData = _openedPocket($, loanId);

        uint256 releasedTotal = pocketData.releasedTotal;
        uint256 releasedPrincipal = pocketData.releasedPrincipal;
        uint256 repaid = releasedPrincipal + pocketData.reserved;
        if (interest > releasedTotal - releasedPrincipal || principal > repaid + pocketData.burnedTotal) {
            revert PocketExceedsReleased(loanId);
        }
        if (pocketData.claimedTotal != 0) revert PocketAlreadyClaimed(loanId);

        uint256 restored = Math.min(principal, repaid);
        pocketData.held += restored;
        pocketData.reserved = repaid - restored;
        pocketData.releasedTotal = releasedTotal - releasedPrincipal - interest;
        pocketData.releasedPrincipal = 0;

        uint256 released = _releasable($, pocketData, loanId);
        _releaseReserved(pocketData, released);
        _syncHolding($, pocketData, loanId);

        if (interest != 0) _burnPlUsd($, interest);

        emit Unreleased(loanId, principal, restored, released, pocketData.reserved, interest);
    }

    function _burnHeld(uint256 loanId, uint256 amount) internal returns (uint256 burned, uint256 covered) {
        PocketStorage storage $ = _getPocketStorage();
        PocketData storage pocketData = _openedPocket($, loanId);

        uint256 held = pocketData.held;
        uint256 fromHeld = Math.min(amount, held);
        uint256 fromReserved = Math.min(amount - fromHeld, pocketData.reserved);
        burned = fromHeld + fromReserved;
        pocketData.held = held - fromHeld;
        pocketData.reserved -= fromReserved;
        pocketData.burnedTotal += burned;
        _syncHolding($, pocketData, loanId);

        if (burned != 0) _burnPlUsd($, burned);
        covered = _coverFrom($, amount - burned, pocketData.snapshotBlock, true, loanId);

        emit Burned(loanId, amount, burned, covered);
    }

    function _cover(uint256 amount) internal returns (uint256) {
        PocketStorage storage $ = _getPocketStorage();
        if (amount != 0) _settleHolding($);
        return _coverFrom($, amount, block.number, false, 0);
    }

    function _settleHolding(PocketStorage storage $) private {
        uint256[] memory loanIds = $.holding.values();
        uint256 from = type(uint256).max;
        for (uint256 i; i < loanIds.length; ++i) {
            PocketData storage pocketData = $.pockets[loanIds[i]];
            if (pocketData.reserved != 0) from = Math.min(from, pocketData.snapshotBlock);
        }
        if (from == type(uint256).max) return;

        Uncovered[] memory uncovered = _uncoveredFrom($, from, false);
        for (uint256 i; i < loanIds.length; ++i) {
            uint256 loanId = loanIds[i];
            PocketData storage pocketData = $.pockets[loanId];
            uint256 reserved = pocketData.reserved;
            if (reserved == 0) continue;

            uint256 loanExposure = _exposureIn(uncovered, loanId, pocketData.snapshotBlock);
            if (reserved > loanExposure) _settle($, pocketData, loanId, reserved - loanExposure);
        }
    }

    function _settle(PocketStorage storage $, PocketData storage pocketData, uint256 loanId, uint256 released) private {
        _releaseReserved(pocketData, released);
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

    function _releaseReserved(PocketData storage pocketData, uint256 amount) private {
        pocketData.reserved -= amount;
        pocketData.releasedTotal += amount;
        pocketData.releasedPrincipal += amount;
    }

    function _syncHolding(PocketStorage storage $, PocketData storage pocketData, uint256 loanId) private {
        if (pocketData.held + pocketData.reserved != 0) $.holding.add(loanId);
        else $.holding.remove(loanId);
    }

    function _releasable(PocketStorage storage $, PocketData storage pocketData, uint256 loanId)
        private
        view
        returns (uint256)
    {
        uint256 reserved = pocketData.reserved;
        if (reserved == 0) return 0;

        uint256 loanExposure = _exposureOf($, loanId, pocketData.snapshotBlock);
        return reserved > loanExposure ? reserved - loanExposure : 0;
    }

    function _exposureOf(PocketStorage storage $, uint256 loanId, uint256 snapshotBlock)
        private
        view
        returns (uint256)
    {
        return _exposureIn(_uncoveredFrom($, snapshotBlock, false), loanId, snapshotBlock);
    }

    function _uncoveredFrom(PocketStorage storage $, uint256 from, bool readClosed)
        private
        view
        returns (Uncovered[] memory uncovered)
    {
        ILoanRegistry registry = $.loanRegistry;
        uint256[] memory loanIds = $.carvedOut.values();
        uncovered = new Uncovered[](loanIds.length);
        for (uint256 i; i < loanIds.length; ++i) {
            uint256 loanId = loanIds[i];
            PocketData storage pocketData = $.pockets[loanId];
            uint256 snapshotBlock = pocketData.snapshotBlock;
            if (snapshotBlock < from) continue;

            uint256 loanOutstanding = registry.outstanding(loanId);
            uint256 held = pocketData.held;
            uncovered[i] = Uncovered({
                loanId: loanId,
                snapshotBlock: snapshotBlock,
                amount: loanOutstanding > held ? loanOutstanding - held : 0,
                closed: readClosed && loanOutstanding == 0 && registry.status(loanId) == ILoanRegistry.LoanStatus.Closed
            });
        }
    }

    function _exposureIn(Uncovered[] memory uncovered, uint256 loanId, uint256 snapshotBlock)
        private
        pure
        returns (uint256 total)
    {
        for (uint256 i; i < uncovered.length; ++i) {
            if (uncovered[i].loanId != loanId && uncovered[i].snapshotBlock >= snapshotBlock) {
                total += uncovered[i].amount;
            }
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
            pocketData.releasedTotal, $.stakedPlUsd.balanceAt(holder, pocketData.snapshotBlock), supplyAtSnapshot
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
