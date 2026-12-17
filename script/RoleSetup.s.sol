// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.34;

import {Script, console} from "forge-std/Script.sol";

import {Deployments} from "./base/Deployments.sol";

import {SetupMinters} from "./roles/SetupMinters.sol";
import {SetupBurners} from "./roles/SetupBurners.sol";
import {SetupProtocolRoles} from "./roles/SetupProtocolRoles.sol";

import {SetupDepositManagerAdmin} from "./roles/SetupDepositManagerAdmin.sol";
import {SetupEmergencyRole} from "./roles/SetupEmergencyRole.sol";
import {SetupWithdrawalQueueManager} from "./roles/SetupWithdrawalQueueManager.sol";
import {SetupWhitelistManagerRole} from "./roles/SetupWhitelistManagerRole.sol";
import {SetupTrustee} from "./roles/SetupTrustee.sol";
import {SetupRiskCouncil} from "./roles/SetupRiskCouncil.sol";
import {SetupCashReporter} from "./roles/SetupCashReporter.sol";
import {SetupSecurityAgent} from "./roles/SetupSecurityAgent.sol";
import {SetupInspectionOperator} from "./roles/SetupInspectionOperator.sol";

contract RoleSetup is Script, Deployments {
    function run(string memory tag) external {
        (new SetupMinters()).run(tag);
        (new SetupBurners()).run(tag);
        (new SetupProtocolRoles()).run(tag);

        (new SetupDepositManagerAdmin()).run(tag);
        (new SetupEmergencyRole()).run(tag);
        (new SetupWithdrawalQueueManager()).run(tag);
        (new SetupWhitelistManagerRole()).run(tag);
        (new SetupTrustee()).run(tag);
        (new SetupRiskCouncil()).run(tag);
        (new SetupCashReporter()).run(tag);
        (new SetupSecurityAgent()).run(tag);
        (new SetupInspectionOperator()).run(tag);
    }
}
