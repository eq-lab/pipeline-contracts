// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.34;

interface IMinter {
    function releaseYield() external returns (uint256);

    function releaseForCarveOut(uint256 amount) external returns (uint256);

    function releasableYield() external view returns (uint256);

    function paused() external view returns (bool);
}
