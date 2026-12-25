// SPDX-License-Identifier: BUSL-1.1
pragma solidity =0.8.34;

import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";

/// @custom:oz-upgrades-unsafe-allow constructor
contract DealToken is ERC20Upgradeable {
    error DealTokenOnlyFactory();
    error DealTokenNonTransferrable();

    /// @custom:storage-location erc7201:pipeline.storage.DealToken
    struct DealTokenStorage {
        address factory;
    }

    // keccak256(abi.encode(uint256(keccak256("pipeline.storage.DealToken")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant DealTokenStorageLocation =
        0x50ef21d101a99b9fc6d1f165bc296ad24180b9eced25889df4e5a414d54e7400;

    function _getDealTokenStorage() private pure returns (DealTokenStorage storage $) {
        assembly {
            $.slot := DealTokenStorageLocation
        }
    }

    constructor() {
        _disableInitializers();
    }

    function initialize(string memory name_, string memory symbol_) external initializer {
        __ERC20_init(name_, symbol_);
        _getDealTokenStorage().factory = msg.sender;
    }

    function mint(address to, uint256 amount) external {
        _onlyFactory();
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        _onlyFactory();
        _burn(from, amount);
    }

    function approve(address, uint256) public pure override returns (bool) {
        revert DealTokenNonTransferrable();
    }

    function factory() public view returns (address) {
        return _getDealTokenStorage().factory;
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) revert DealTokenNonTransferrable();
        super._update(from, to, value);
    }

    function _onlyFactory() private view {
        if (msg.sender != factory()) revert DealTokenOnlyFactory();
    }
}
