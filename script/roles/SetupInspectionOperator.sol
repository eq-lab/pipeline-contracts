// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.34;

import {Script} from "forge-std/Script.sol";

import {Deployments} from "../base/Deployments.sol";

import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {PipelineSecurityRecordNft} from "../../src/PipelineSecurityRecordNft.sol";

contract SetupInspectionOperator is Script, Deployments {
    uint64 constant INSPECTION_OPERATOR_ROLE_ID = uint64(bytes8(keccak256("INSPECTION_OPERATOR_ROLE")));

    function run(string memory tag) external {
        deploymentTag = tag;

        AccessManager accessManager = AccessManager(readPlain("AccessManager"));
        (address recordNft,) = readUpgradeable("PipelineSecurityRecordNft");

        bytes4[] memory nftSelectors = new bytes4[](1);
        nftSelectors[0] = PipelineSecurityRecordNft.recordInspection.selector;

        address inspectionOperator = address(uint160(uint256(valueOf("InspectionOperator", false))));
        uint32 delay = uint32(uint256(valueOf("InspectionOperator__Delay", true)));

        vm.startBroadcast();
        accessManager.setTargetFunctionRole(recordNft, nftSelectors, INSPECTION_OPERATOR_ROLE_ID);
        accessManager.grantRole(INSPECTION_OPERATOR_ROLE_ID, inspectionOperator, delay);
        vm.stopBroadcast();
    }
}
