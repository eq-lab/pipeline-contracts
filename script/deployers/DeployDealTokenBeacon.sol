// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.34;

import {Upgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";

import {BaseDeployer} from "../base/BaseDeployer.sol";

contract DeployDealTokenBeacon is BaseDeployer {
    constructor(string memory tag) BaseDeployer(tag) {}

    function key() public pure override returns (string memory) {
        return "DealTokenBeacon";
    }

    function _deployPlain() internal override returns (address) {
        return Upgrades.deployBeacon("DealToken.sol", readPlain("AccessManager"));
    }

    function run(string memory tag) external returns (address) {
        deploymentTag = tag;
        return deployPlain();
    }
}
