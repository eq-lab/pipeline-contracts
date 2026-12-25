// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.34;

import {Script} from "forge-std/Script.sol";

import {Deployments} from "../base/Deployments.sol";

import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {PipelineLoanRegistry} from "../../src/PipelineLoanRegistry.sol";
import {PipelineSecurityRecordNft} from "../../src/PipelineSecurityRecordNft.sol";
import {MinterUpgradeable} from "../../src/minter/MinterUpgradeable.sol";
import {SecurityRegistryUpgradeable} from "../../src/securityRegistry/SecurityRegistryUpgradeable.sol";

contract SetupRiskCouncil is Script, Deployments {
    uint64 constant RISK_COUNCIL_ROLE_ID = uint64(bytes8(keccak256("RISK_COUNCIL_ROLE")));

    function run(string memory tag) external {
        deploymentTag = tag;

        AccessManager accessManager = AccessManager(readPlain("AccessManager"));
        (address loanRegistry,) = readUpgradeable("PipelineLoanRegistry");
        (address securityRegistry,) = readUpgradeable("PipelineSecurityRegistry");
        (address recordNft,) = readUpgradeable("PipelineSecurityRecordNft");
        (address minter,) = readUpgradeable("PipelineMinter");

        bytes4[] memory registrySelectors = new bytes4[](8);
        registrySelectors[0] = PipelineLoanRegistry.drawLoan.selector;
        registrySelectors[1] = PipelineLoanRegistry.rollover.selector;
        registrySelectors[2] = PipelineLoanRegistry.amendEconomics.selector;
        registrySelectors[3] = PipelineLoanRegistry.setDefault.selector;
        registrySelectors[4] = PipelineLoanRegistry.writeDown.selector;
        registrySelectors[5] = PipelineLoanRegistry.adjustInterest.selector;
        registrySelectors[6] = PipelineLoanRegistry.cure.selector;
        registrySelectors[7] = PipelineLoanRegistry.closeDefaulted.selector;

        bytes4[] memory securitySelectors = new bytes4[](4);
        securitySelectors[0] = SecurityRegistryUpgradeable.setTerms.selector;
        securitySelectors[1] = SecurityRegistryUpgradeable.resolveFlag.selector;
        securitySelectors[2] = SecurityRegistryUpgradeable.releaseWithConsent.selector;
        securitySelectors[3] = SecurityRegistryUpgradeable.cancelEnforcement.selector;

        bytes4[] memory nftSelectors = new bytes4[](1);
        nftSelectors[0] = PipelineSecurityRecordNft.setInspectors.selector;

        bytes4[] memory minterSelectors = new bytes4[](4);
        minterSelectors[0] = MinterUpgradeable.reverseDisburse.selector;
        minterSelectors[1] = MinterUpgradeable.reverseRepay.selector;
        minterSelectors[2] = MinterUpgradeable.recordCorrection.selector;
        minterSelectors[3] = MinterUpgradeable.correctVaultMint.selector;

        address riskCouncil = address(uint160(uint256(valueOf("RiskCouncil", false))));
        uint32 delay = uint32(uint256(valueOf("RiskCouncil__Delay", true)));

        vm.startBroadcast();
        accessManager.setTargetFunctionRole(loanRegistry, registrySelectors, RISK_COUNCIL_ROLE_ID);
        accessManager.setTargetFunctionRole(securityRegistry, securitySelectors, RISK_COUNCIL_ROLE_ID);
        accessManager.setTargetFunctionRole(recordNft, nftSelectors, RISK_COUNCIL_ROLE_ID);
        accessManager.setTargetFunctionRole(minter, minterSelectors, RISK_COUNCIL_ROLE_ID);
        accessManager.grantRole(RISK_COUNCIL_ROLE_ID, riskCouncil, delay);
        vm.stopBroadcast();
    }
}
