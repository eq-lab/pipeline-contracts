// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.34;

import {Script} from "forge-std/Script.sol";

import {Deployments} from "../base/Deployments.sol";

import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {PipelineSecurityRecordNft} from "../../src/PipelineSecurityRecordNft.sol";
import {SecurityRegistryUpgradeable} from "../../src/securityRegistry/SecurityRegistryUpgradeable.sol";

contract SetupSecurityAgent is Script, Deployments {
    uint64 constant SECURITY_AGENT_ROLE_ID = uint64(bytes8(keccak256("SECURITY_AGENT_ROLE")));

    function run(string memory tag) external {
        deploymentTag = tag;

        AccessManager accessManager = AccessManager(readPlain("AccessManager"));
        (address securityRegistry,) = readUpgradeable("PipelineSecurityRegistry");
        (address recordNft,) = readUpgradeable("PipelineSecurityRecordNft");

        bytes4[] memory securitySelectors = new bytes4[](9);
        securitySelectors[0] = SecurityRegistryUpgradeable.register.selector;
        securitySelectors[1] = SecurityRegistryUpgradeable.perfect.selector;
        securitySelectors[2] = SecurityRegistryUpgradeable.handover.selector;
        securitySelectors[3] = SecurityRegistryUpgradeable.attest.selector;
        securitySelectors[4] = SecurityRegistryUpgradeable.release.selector;
        securitySelectors[5] = SecurityRegistryUpgradeable.payDown.selector;
        securitySelectors[6] = SecurityRegistryUpgradeable.reportMandateBreach.selector;
        securitySelectors[7] = SecurityRegistryUpgradeable.startEnforcement.selector;
        securitySelectors[8] = SecurityRegistryUpgradeable.markEnforced.selector;

        bytes4[] memory nftSelectors = new bytes4[](1);
        nftSelectors[0] = PipelineSecurityRecordNft.addDoc.selector;

        address securityAgent = address(uint160(uint256(valueOf("SecurityAgent", false))));
        uint32 delay = uint32(uint256(valueOf("SecurityAgent__Delay", true)));

        vm.startBroadcast();
        accessManager.setTargetFunctionRole(securityRegistry, securitySelectors, SECURITY_AGENT_ROLE_ID);
        accessManager.setTargetFunctionRole(recordNft, nftSelectors, SECURITY_AGENT_ROLE_ID);
        accessManager.grantRole(SECURITY_AGENT_ROLE_ID, securityAgent, delay);
        vm.stopBroadcast();
    }
}
