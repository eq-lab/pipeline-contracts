// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.34;

import {Script} from "forge-std/Script.sol";

import {Deployments} from "../base/Deployments.sol";

import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {PipelineLoanRegistry} from "../../src/PipelineLoanRegistry.sol";
import {DealTokenFactoryUpgradeable} from "../../src/dealTokenFactory/DealTokenFactoryUpgradeable.sol";
import {MinterUpgradeable} from "../../src/minter/MinterUpgradeable.sol";
import {SecurityRegistryUpgradeable} from "../../src/securityRegistry/SecurityRegistryUpgradeable.sol";

contract SetupTrustee is Script, Deployments {
    uint64 constant TRUSTEE_ROLE_ID = uint64(bytes8(keccak256("TRUSTEE_ROLE")));

    function run(string memory tag) external {
        deploymentTag = tag;

        AccessManager accessManager = AccessManager(readPlain("AccessManager"));
        (address loanRegistry,) = readUpgradeable("PipelineLoanRegistry");
        (address securityRegistry,) = readUpgradeable("PipelineSecurityRegistry");
        (address dealTokenFactory,) = readUpgradeable("PipelineDealTokenFactory");
        (address minter,) = readUpgradeable("PipelineMinter");

        bytes4[] memory registrySelectors = new bytes4[](2);
        registrySelectors[0] = PipelineLoanRegistry.updateMutable.selector;
        registrySelectors[1] = PipelineLoanRegistry.closeLoan.selector;

        bytes4[] memory securitySelectors = new bytes4[](2);
        securitySelectors[0] = SecurityRegistryUpgradeable.revalue.selector;
        securitySelectors[1] = SecurityRegistryUpgradeable.recordExtensionConsent.selector;

        bytes4[] memory factorySelectors = new bytes4[](1);
        factorySelectors[0] = DealTokenFactoryUpgradeable.registerDeal.selector;

        bytes4[] memory minterSelectors = new bytes4[](8);
        minterSelectors[0] = MinterUpgradeable.assignWireIn.selector;
        minterSelectors[1] = MinterUpgradeable.returnWireIn.selector;
        minterSelectors[2] = MinterUpgradeable.disburse.selector;
        minterSelectors[3] = MinterUpgradeable.settleWireOut.selector;
        minterSelectors[4] = MinterUpgradeable.cancelWireOut.selector;
        minterSelectors[5] = MinterUpgradeable.openRamp.selector;
        minterSelectors[6] = MinterUpgradeable.closeRamp.selector;
        minterSelectors[7] = MinterUpgradeable.recordExpense.selector;

        address trustee = address(uint160(uint256(valueOf("Trustee", false))));
        uint32 delay = uint32(uint256(valueOf("Trustee__Delay", true)));

        vm.startBroadcast();
        accessManager.setTargetFunctionRole(loanRegistry, registrySelectors, TRUSTEE_ROLE_ID);
        accessManager.setTargetFunctionRole(securityRegistry, securitySelectors, TRUSTEE_ROLE_ID);
        accessManager.setTargetFunctionRole(dealTokenFactory, factorySelectors, TRUSTEE_ROLE_ID);
        accessManager.setTargetFunctionRole(minter, minterSelectors, TRUSTEE_ROLE_ID);
        accessManager.grantRole(TRUSTEE_ROLE_ID, trustee, delay);
        vm.stopBroadcast();
    }
}
