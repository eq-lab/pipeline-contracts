// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.34;

import {Script} from "forge-std/Script.sol";

import {Deployments} from "../base/Deployments.sol";

import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {MinterUpgradeable} from "../../src/minter/MinterUpgradeable.sol";

contract SetupCashReporter is Script, Deployments {
    uint64 constant CASH_REPORTER_ROLE_ID = uint64(bytes8(keccak256("CASH_REPORTER_ROLE")));

    function run(string memory tag) external {
        deploymentTag = tag;

        AccessManager accessManager = AccessManager(readPlain("AccessManager"));
        (address minter,) = readUpgradeable("PipelineMinter");

        bytes4[] memory minterSelectors = new bytes4[](4);
        minterSelectors[0] = MinterUpgradeable.recordWireIn.selector;
        minterSelectors[1] = MinterUpgradeable.repay.selector;
        minterSelectors[2] = MinterUpgradeable.mintYield.selector;
        minterSelectors[3] = MinterUpgradeable.mintPocketInterest.selector;

        address cashReporter = address(uint160(uint256(valueOf("CashReporter", false))));
        uint32 delay = uint32(uint256(valueOf("CashReporter__Delay", true)));

        vm.startBroadcast();
        accessManager.setTargetFunctionRole(minter, minterSelectors, CASH_REPORTER_ROLE_ID);
        accessManager.grantRole(CASH_REPORTER_ROLE_ID, cashReporter, delay);
        vm.stopBroadcast();
    }
}
