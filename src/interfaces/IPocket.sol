// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.34;

interface IPocket {
    function open(uint256 loanId, uint256 amount, uint256 snapshotBlock, uint256 supplyAtSnapshot) external;

    function openReversal(
        uint256 loanId,
        uint256 principal,
        uint256 amount,
        uint256 snapshotBlock,
        uint256 supplyAtSnapshot
    ) external;

    function release(uint256 loanId, uint256 principal, uint256 interest) external returns (uint256 freed);

    function unrelease(uint256 loanId, uint256 principal, uint256 interest) external;

    function burn(uint256 loanId, uint256 amount) external returns (uint256 burned, uint256 covered);

    function cover(uint256 amount) external returns (uint256 covered);

    function claim(uint256 loanId, address holder) external returns (uint256 paid);

    function hasHolders(uint256 loanId) external view returns (bool);

    function uncovered(uint256 loanId) external view returns (uint256);
}
