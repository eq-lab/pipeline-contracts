// SPDX-License-Identifier: BUSL-1.1
pragma solidity =0.8.34;

import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {
    ERC4626Upgradeable,
    IERC20
} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import {
    AccessManagedUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/manager/AccessManagedUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IMinter} from "./interfaces/IMinter.sol";
import {IPocket} from "./interfaces/IPocket.sol";
import {IStakedPipelineUSD} from "./interfaces/IStakedPipelineUSD.sol";
import {ERC20CheckpointsUpgradeable} from "./stakedPipelineUSD/ERC20CheckpointsUpgradeable.sol";

/// @custom:oz-upgrades-unsafe-allow constructor
contract StakedPipelineUSD is
    UUPSUpgradeable,
    ERC4626Upgradeable,
    ERC20CheckpointsUpgradeable,
    AccessManagedUpgradeable,
    PausableUpgradeable,
    IStakedPipelineUSD
{
    using SafeERC20 for IERC20;

    uint256 private constant IMPAIRED_FLOOR_DIVISOR = 100;

    event CarvedOut(uint256 indexed loanId, uint256 amount, uint256 moved, uint256 snapshotBlock);
    event Pulled(uint256 amount, uint256 pulled);
    event PocketSet(address pocket);
    event MinterSet(address minter);

    error StakedPipelineUSDCarveOutBlock();
    error StakedPipelineUSDNotConfigured();
    error StakedPipelineUSDZeroAddress();
    error StakedPipelineUSDSameValue();
    error StakedPipelineUSDZeroShares();
    error StakedPipelineUSDMaxAssetsExceeded();
    error StakedPipelineUSDVaultImpaired();

    /// @custom:storage-location erc7201:pipeline.storage.StakedPipelineUSD
    struct StakedPipelineUSDStorage {
        IPocket pocket;
        uint256 carveOutBlock;
        IMinter minter;
        uint8 decimalsOffset;
    }

    // keccak256(abi.encode(uint256(keccak256("pipeline.storage.StakedPipelineUSD")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant StakedPipelineUSDStorageLocation =
        0xecaca97656fa4b9ea10ef4e716015ee2a861abf104e122b2305c4ee7bc672500;

    function _getStakedPipelineUSDStorage() private pure returns (StakedPipelineUSDStorage storage $) {
        assembly {
            $.slot := StakedPipelineUSDStorageLocation
        }
    }

    constructor() {
        _disableInitializers();
    }

    function initialize(IERC20 asset, address authority, uint8 decimalsOffset) external initializer {
        __ERC20_init("Staked Pipeline USD", "sPLUSD");
        __ERC4626_init(asset);
        __AccessManaged_init(authority);
        _getStakedPipelineUSDStorage().decimalsOffset = decimalsOffset;
    }

    function carveOut(uint256 loanId, uint256 amount) external restricted returns (uint256 moved) {
        IPocket _pocket;
        uint256 supply;
        (_pocket, moved, supply) = _moveToPocket(amount);
        uint256 supplyAtSnapshot = moved == 0 && amount != 0 ? 0 : supply;
        _pocket.open(loanId, moved, block.number, supplyAtSnapshot);

        emit CarvedOut(loanId, amount, moved, block.number);
    }

    function carveOutReversal(uint256 loanId, uint256 principal) external restricted returns (uint256 moved) {
        IPocket _pocket;
        uint256 supply;
        (_pocket, moved, supply) = _moveToPocket(principal);
        _pocket.openReversal(loanId, principal, moved, block.number, supply);

        emit CarvedOut(loanId, principal, moved, block.number);
    }

    function pull(uint256 amount) external restricted returns (uint256 pulled) {
        pulled = _sendAssets(msg.sender, amount);

        emit Pulled(amount, pulled);
    }

    function setPocket(address newPocket) external restricted {
        if (newPocket == address(0)) revert StakedPipelineUSDZeroAddress();

        StakedPipelineUSDStorage storage $ = _getStakedPipelineUSDStorage();
        if (address($.pocket) == newPocket) revert StakedPipelineUSDSameValue();
        $.pocket = IPocket(newPocket);

        emit PocketSet(newPocket);
    }

    function setMinter(address newMinter) external restricted {
        if (newMinter == address(0)) revert StakedPipelineUSDZeroAddress();

        StakedPipelineUSDStorage storage $ = _getStakedPipelineUSDStorage();
        if (address($.minter) == newMinter) revert StakedPipelineUSDSameValue();
        $.minter = IMinter(newMinter);

        emit MinterSet(newMinter);
    }

    function pause() external restricted {
        _pause();
    }

    function unpause() external restricted {
        _unpause();
    }

    function pocket() external view returns (address) {
        return address(_getStakedPipelineUSDStorage().pocket);
    }

    function minter() external view returns (address) {
        return address(_getStakedPipelineUSDStorage().minter);
    }

    function deposit(uint256 assets, address receiver)
        public
        override(ERC4626Upgradeable, IERC4626)
        whenNotPaused
        returns (uint256 shares)
    {
        _releaseForEntry();
        return super.deposit(assets, receiver);
    }

    function mint(uint256 shares, address receiver)
        public
        override(ERC4626Upgradeable, IERC4626)
        whenNotPaused
        returns (uint256 assets)
    {
        _releaseForEntry();
        return super.mint(shares, receiver);
    }

    function mintWithMax(uint256 shares, uint256 maxAssets, address receiver) external returns (uint256 assets) {
        assets = mint(shares, receiver);
        if (assets > maxAssets) revert StakedPipelineUSDMaxAssetsExceeded();
    }

    function withdraw(uint256 assets, address receiver, address owner)
        public
        override(ERC4626Upgradeable, IERC4626)
        whenNotPaused
        returns (uint256 shares)
    {
        _releaseVestedYield();
        return super.withdraw(assets, receiver, owner);
    }

    function redeem(uint256 shares, address receiver, address owner)
        public
        override(ERC4626Upgradeable, IERC4626)
        whenNotPaused
        returns (uint256 assets)
    {
        _releaseVestedYield();
        return super.redeem(shares, receiver, owner);
    }

    function decimals() public view override(ERC20Upgradeable, ERC4626Upgradeable, IERC20Metadata) returns (uint8) {
        return super.decimals();
    }

    function totalAssets() public view override(ERC4626Upgradeable, IERC4626) returns (uint256) {
        IMinter _minter = _getStakedPipelineUSDStorage().minter;
        if (address(_minter) == address(0)) return _held();
        return _held() + _minter.releasableYield();
    }

    function maxDeposit(address) public view override(ERC4626Upgradeable, IERC4626) returns (uint256) {
        return _entryLimit();
    }

    function maxMint(address) public view override(ERC4626Upgradeable, IERC4626) returns (uint256) {
        return _entryLimit();
    }

    function maxWithdraw(address owner) public view override(ERC4626Upgradeable, IERC4626) returns (uint256) {
        return _blocked() ? 0 : super.maxWithdraw(owner);
    }

    function maxRedeem(address owner) public view override(ERC4626Upgradeable, IERC4626) returns (uint256) {
        return _blocked() ? 0 : super.maxRedeem(owner);
    }

    function _convertToShares(uint256 assets, Math.Rounding rounding) internal view override returns (uint256) {
        if (totalSupply() == 0) return assets * 10 ** _decimalsOffset();
        return super._convertToShares(assets, rounding);
    }

    function _convertToAssets(uint256 shares, Math.Rounding rounding) internal view override returns (uint256) {
        if (totalSupply() == 0) return Math.mulDiv(shares, 1, 10 ** _decimalsOffset(), rounding);
        return super._convertToAssets(shares, rounding);
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        if (shares == 0) revert StakedPipelineUSDZeroShares();
        super._deposit(caller, receiver, assets, shares);
    }

    function _decimalsOffset() internal view override returns (uint8) {
        return _getStakedPipelineUSDStorage().decimalsOffset;
    }

    function _moveToPocket(uint256 amount) private returns (IPocket _pocket, uint256 moved, uint256 supply) {
        StakedPipelineUSDStorage storage $ = _getStakedPipelineUSDStorage();
        _pocket = $.pocket;
        IMinter _minter = $.minter;
        if (address(_pocket) == address(0) || address(_minter) == address(0)) {
            revert StakedPipelineUSDNotConfigured();
        }

        supply = totalSupply();
        if (supply != 0) {
            _minter.releaseForCarveOut(amount);
            moved = _sendAssets(address(_pocket), amount);
        }
        $.carveOutBlock = block.number;
    }

    function _releaseVestedYield() private {
        StakedPipelineUSDStorage storage $ = _getStakedPipelineUSDStorage();
        if ($.carveOutBlock == block.number) revert StakedPipelineUSDCarveOutBlock();

        IMinter _minter = $.minter;
        if (address(_minter) == address(0)) revert StakedPipelineUSDNotConfigured();
        if (msg.sender != address(_minter)) _minter.releaseYield();
    }

    function _releaseForEntry() private {
        _releaseVestedYield();
        if (_impaired(_held())) revert StakedPipelineUSDVaultImpaired();
    }

    function _entryLimit() private view returns (uint256) {
        return _blocked() || _impaired(totalAssets()) ? 0 : type(uint256).max;
    }

    function _blocked() private view returns (bool) {
        StakedPipelineUSDStorage storage $ = _getStakedPipelineUSDStorage();
        IMinter _minter = $.minter;
        return paused() || $.carveOutBlock == block.number || address(_minter) == address(0) || _minter.paused();
    }

    function _impaired(uint256 vaultAssets) private view returns (bool) {
        uint256 offset = 10 ** _decimalsOffset();
        uint256 floorUnit = offset * IMPAIRED_FLOOR_DIVISOR;
        uint256 supply = totalSupply();
        if (vaultAssets == 0) return supply != 0 && 2 * supply + offset > floorUnit;
        return supply >= floorUnit && vaultAssets * floorUnit < supply;
    }

    function _held() private view returns (uint256) {
        return IERC20(asset()).balanceOf(address(this));
    }

    function _sendAssets(address to, uint256 amount) private returns (uint256 sent) {
        sent = Math.min(amount, _held());
        if (sent != 0) _transferAssets(to, sent);
    }

    function _transferAssets(address to, uint256 amount) private {
        IERC20(asset()).safeTransfer(to, amount);
    }

    function _update(address from, address to, uint256 value)
        internal
        override(ERC20Upgradeable, ERC20CheckpointsUpgradeable)
    {
        if (_getStakedPipelineUSDStorage().carveOutBlock == block.number) {
            revert StakedPipelineUSDCarveOutBlock();
        }
        super._update(from, to, value);
    }

    function _authorizeUpgrade(address newImplementation) internal override restricted {}
}
