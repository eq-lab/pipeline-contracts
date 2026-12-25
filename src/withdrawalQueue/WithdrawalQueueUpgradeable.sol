// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import {SafeERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

import {IPipelineUSD} from "../interfaces/IPipelineUSD.sol";
import {VerifiedRequestsQueueUpgradeable} from "../requestsQueue/VerifiedRequestsQueueUpgradeable.sol";

abstract contract WithdrawalQueueUpgradeable is PausableUpgradeable, VerifiedRequestsQueueUpgradeable {
    using SafeERC20 for IERC20;
    using SafeERC20 for IPipelineUSD;

    event WithdrawalRequested(address indexed withdrawer, uint256 indexed requestId, uint256 amount, uint256 queued);
    event AssetHolderSet(address indexed assetHolder);

    error WithdrawalQueueZeroAddress();
    error WithdrawalQueueSameValue();
    error WithdrawalQueueTooEarly();
    error WithdrawalQueueUserFrozen(address user);

    /// @custom:storage-location erc7201:pipeline.storage.WithdrawalQueue
    struct WithdrawalQueueStorage {
        // cumulative total of all withdrawal requests included the ones that have already been claimed
        uint256 totalQueued;
        // total of all the requests that have been claimed
        uint256 totalClaimed;
        IPipelineUSD share;
        IERC20 asset;
        address assetHolder;
        mapping(uint256 requestId => uint256) queued;
        // Fenwick tree of claimed amounts over requestId + 1; queried for the total claimed after a request
        mapping(uint256 node => uint256) claimedTree;
    }

    // keccak256(abi.encode(uint256(keccak256("pipeline.storage.WithdrawalQueue")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant WithdrawalQueueStorageLocation =
        0x4cac70af0cf2a7940d95a04f5e319da114dcc73860d034caf69b06ca0a374600;

    function _getWithdrawalQueueStorage() private pure returns (WithdrawalQueueStorage storage $) {
        assembly {
            $.slot := WithdrawalQueueStorageLocation
        }
    }

    function __WithdrawalQueue_init(
        string memory name,
        string memory version,
        address verifier,
        address share,
        address asset,
        address _assetHolder
    ) internal onlyInitializing {
        __VerifiedRequestsQueue_init(name, version, verifier);
        __WithdrawalQueue_init_unchained(share, asset, _assetHolder);
    }

    function __WithdrawalQueue_init_unchained(address share, address asset, address _assetHolder)
        internal
        onlyInitializing
    {
        WithdrawalQueueStorage storage $ = _getWithdrawalQueueStorage();
        $.share = IPipelineUSD(share);
        $.asset = IERC20(asset);

        _setAssetHolder(_assetHolder);
    }

    function requestWithdrawal(uint256 amount)
        external
        virtual
        whenNotPaused
        returns (uint256 requestId, uint256 queued)
    {
        requestId = _enqueueRequest(msg.sender, amount);

        WithdrawalQueueStorage storage $ = _getWithdrawalQueueStorage();
        queued = $.totalQueued + amount;
        $.totalQueued = queued;
        $.queued[requestId] = queued;
        $.share.safeTransferFrom(msg.sender, address(this), amount);

        emit WithdrawalRequested(msg.sender, requestId, amount, queued);
    }

    function claimWithdrawal(uint256 requestId, bytes calldata verifierSignature)
        external
        virtual
        whenNotPaused
        returns (uint256 amount)
    {
        return _claimWithdrawal(requestId, verifierSignature);
    }

    function setAssetHolder(address newAssetHolder) external virtual;

    function withdrawalRequestQueued(uint256 requestId) external view returns (uint256) {
        return _getWithdrawalQueueStorage().queued[requestId];
    }

    function queueMetadata() external view returns (uint256 totalQueued, uint256 totalClaimed) {
        WithdrawalQueueStorage storage $ = _getWithdrawalQueueStorage();
        return ($.totalQueued, $.totalClaimed);
    }

    function claimableAmount() public view returns (uint256) {
        return _claimableAmount(_getWithdrawalQueueStorage());
    }

    function isClaimable(uint256 requestId) external view returns (bool) {
        WithdrawalQueueStorage storage $ = _getWithdrawalQueueStorage();
        Request memory request = requests(requestId);
        return request.amount != 0 && !request.claimed && $.share.hasAccess(request.user)
            && $.queued[requestId] + _claimedAfter($, requestId) <= claimableAmount();
    }

    function assetHolder() external view returns (address) {
        return address(_getWithdrawalQueueStorage().assetHolder);
    }

    function convertToShares(uint256 assets) public view virtual returns (uint256 shares) {
        return assets;
    }

    function convertToAssets(uint256 shares) public view virtual returns (uint256 assets) {
        return shares;
    }

    function _claimWithdrawal(uint256 requestId, bytes calldata verifierSignature)
        internal
        virtual
        returns (uint256 amount)
    {
        uint256 requestAmount = _claimRequest(requestId, verifierSignature);

        WithdrawalQueueStorage storage $ = _getWithdrawalQueueStorage();
        if (!$.share.hasAccess(msg.sender)) revert WithdrawalQueueUserFrozen(msg.sender);
        if ($.queued[requestId] + _claimedAfter($, requestId) > _claimableAmount($)) revert WithdrawalQueueTooEarly();

        amount = convertToAssets(requestAmount);
        $.totalClaimed += requestAmount;
        for (uint256 node = requestId + 1; node != 0; node &= node - 1) {
            $.claimedTree[node] += requestAmount;
        }

        $.asset.safeTransferFrom($.assetHolder, msg.sender, amount);
        $.share.burn(requestAmount);
    }

    function _setAssetHolder(address newAssetHolder) internal {
        if (newAssetHolder == address(0)) revert WithdrawalQueueZeroAddress();

        WithdrawalQueueStorage storage $ = _getWithdrawalQueueStorage();
        if ($.assetHolder == newAssetHolder) revert WithdrawalQueueSameValue();
        $.assetHolder = newAssetHolder;

        emit AssetHolderSet(newAssetHolder);
    }

    function _claimableAmount(WithdrawalQueueStorage storage $) private view returns (uint256) {
        return $.totalClaimed + convertToShares($.asset.balanceOf($.assetHolder));
    }

    // total claimed by requests after requestId, so out-of-order claims behind a request don't count toward its turn
    function _claimedAfter(WithdrawalQueueStorage storage $, uint256 requestId) private view returns (uint256 claimed) {
        uint256 count = nextRequestId();
        for (uint256 node = requestId + 1; node <= count; node += node & (~node + 1)) {
            claimed += $.claimedTree[node];
        }
    }

    function _asset() internal view returns (address) {
        return address(_getWithdrawalQueueStorage().asset);
    }

    function _share() internal view returns (address) {
        return address(_getWithdrawalQueueStorage().share);
    }
}
