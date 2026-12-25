// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.34;

import {Test} from "forge-std/Test.sol";

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

import {PipelineUSD} from "../src/PipelineUSD.sol";
import {StakedPipelineUSD} from "../src/StakedPipelineUSD.sol";
import {WhitelistRegistry} from "../src/WhitelistRegistry.sol";
import {PipelineDepositManager} from "../src/PipelineDepositManager.sol";
import {PipelineWithdrawalQueue} from "../src/PipelineWithdrawalQueue.sol";
import {PipelineLoanRegistry} from "../src/PipelineLoanRegistry.sol";
import {PipelineLoanRegistryReader} from "../src/PipelineLoanRegistryReader.sol";
import {PipelinePocket} from "../src/PipelinePocket.sol";
import {PipelineMinter} from "../src/PipelineMinter.sol";
import {PipelineMinterReader} from "../src/PipelineMinterReader.sol";
import {PipelineSecurityRegistry} from "../src/PipelineSecurityRegistry.sol";
import {PipelineSecurityRecordNft} from "../src/PipelineSecurityRecordNft.sol";
import {PipelineSecurityRegistryReader} from "../src/PipelineSecurityRegistryReader.sol";
import {PipelineDealTokenFactory} from "../src/PipelineDealTokenFactory.sol";

import {WhitelistAccessUpgradeable} from "../src/whitelist/WhitelistAccessUpgradeable.sol";
import {DepositManagerUpgradeable} from "../src/depositManager/DepositManagerUpgradeable.sol";
import {RateLimiterUpgradeable} from "../src/depositManager/RateLimiterUpgradeable.sol";
import {WithdrawalQueueUpgradeable} from "../src/withdrawalQueue/WithdrawalQueueUpgradeable.sol";
import {WithdrawalQueueShutdownUpgradeable} from "../src/withdrawalQueue/WithdrawalQueueShutdownUpgradeable.sol";
import {VerifiedRequestsQueueUpgradeable} from "../src/requestsQueue/VerifiedRequestsQueueUpgradeable.sol";
import {MinterUpgradeable} from "../src/minter/MinterUpgradeable.sol";
import {SecurityRegistryUpgradeable} from "../src/securityRegistry/SecurityRegistryUpgradeable.sol";
import {DealTokenFactoryUpgradeable} from "../src/dealTokenFactory/DealTokenFactoryUpgradeable.sol";
import {DealToken} from "../src/dealTokenFactory/DealToken.sol";

import {USDCMock} from "./mocks/USDCMock.t.sol";

contract PipelineTestSetUp is Test {
    AccessManager public authority;
    WhitelistRegistry public whitelistRegistry;
    PipelineUSD public plUsd;
    StakedPipelineUSD public sPlUsd;
    PipelineDepositManager public depositManager;
    PipelineWithdrawalQueue public withdrawalQueue;
    PipelineLoanRegistry public loanRegistry;
    PipelineLoanRegistryReader public loanRegistryReader;
    PipelinePocket public pocket;
    PipelineMinter public minter;
    PipelineMinterReader public minterReader;
    PipelineSecurityRegistry public securityRegistry;
    PipelineSecurityRecordNft public securityRecordNft;
    PipelineSecurityRegistryReader public securityRegistryReader;
    PipelineDealTokenFactory public dealTokenFactory;
    UpgradeableBeacon public dealTokenBeacon;
    USDCMock public usdc = new USDCMock();

    uint256 depositVerifierPrivateKey = uint256(bytes32("depositVerifier"));
    uint256 withdrawalVerifierPrivateKey = uint256(bytes32("withdrawalVerifier"));

    address public admin = makeAddr("admin");
    address public upgrader = makeAddr("upgrader");
    address public pauser = makeAddr("pauser");
    address public whitelistAdmin = makeAddr("whitelistAdmin");
    address public depositManagerAdmin = makeAddr("depositManagerAdmin");
    address public depositVerifier = vm.addr(depositVerifierPrivateKey);
    address public queueManager = makeAddr("queueManager");
    address public withdrawalVerifier = vm.addr(withdrawalVerifierPrivateKey);
    address public loanRegistryManager = makeAddr("loanRegistryManager");
    address public mintCaller = makeAddr("mintCaller");
    address public minterOps = makeAddr("minterOps");
    address public securityAgent = makeAddr("securityAgent");
    address public securityRiskCouncil = makeAddr("securityRiskCouncil");
    address public securityValuer = makeAddr("securityValuer");
    address public securityInspectionOperator = makeAddr("securityInspectionOperator");
    address public securityTrustee = makeAddr("securityTrustee");
    address public inspector = makeAddr("inspector");
    address public capitalWallet = makeAddr("capitalWallet");
    address public custodian = makeAddr("custodian");
    address public yieldSource = makeAddr("yieldSource");
    address public yieldCustody = makeAddr("yieldCustody");
    address public tokenHolder = makeAddr("tokenHolder");
    address public treasury = makeAddr("treasury");

    uint256 yieldBookings;
    uint256 minDeposit = 1_000_000_000;
    uint32 maxFeeBps = 2_000;
    uint256 maxResidual = 1_000;
    RateLimiterUpgradeable.RateLimitConfig public rateLimitConfigDefault = RateLimiterUpgradeable.RateLimitConfig({
        txLimit: 5_000_000_000_000, windowLimit: 10_000_000_000_000, window: 86400 * 7, shift: 86400 * 3
    });
    RateLimiterUpgradeable.RateLimitConfig public minterRateLimitConfig = RateLimiterUpgradeable.RateLimitConfig({
        txLimit: 5_000_000_000_000_000, windowLimit: 10_000_000_000_000_000, window: 86400, shift: 0
    });

    function setUp() public virtual {
        _setUpAuthority();
        _setUpWhitelistRegistry();
        _setUpPlUsd();
        _setUpSPlUsd();
        _setupLoanRegistry();
        _setUpSecurityRegistry();
        _setUpDealTokenFactory();
        _setUpMinterContract();

        _setUpPauser();
        _setUpWhitelistAdmin();
        _setupLoanRegistryManager();
        _setUpMinter();
        _setUpMinterOperators();
        _setUpYieldCustodians();
        _setUpLoanRegistryRole();
        _setUpStakedPlUsdRole();
        _setUpPlUsdHolders();

        _setUpDepositManager();
        _setUpDepositManagerAdmin();

        _setupWithdrawalQueue();
        _setUpQueueManager();

        _setUpUpgrader();
    }

    function _setUpAuthority() private {
        authority = new AccessManager(admin);
    }

    function _setUpWhitelistRegistry() private {
        WhitelistRegistry implementation = new WhitelistRegistry();
        bytes memory data = abi.encodeWithSelector(WhitelistRegistry.initialize.selector, address(authority));
        whitelistRegistry = WhitelistRegistry(address(new ERC1967Proxy(address(implementation), data)));
    }

    function _setUpPlUsd() private {
        PipelineUSD implementation = new PipelineUSD();
        bytes memory data =
            abi.encodeWithSelector(PipelineUSD.initialize.selector, address(authority), address(whitelistRegistry));
        plUsd = PipelineUSD(address(new ERC1967Proxy(address(implementation), data)));
    }

    function _setUpSPlUsd() private {
        StakedPipelineUSD implementation = new StakedPipelineUSD();
        bytes memory data =
            abi.encodeCall(StakedPipelineUSD.initialize, (IERC20(address(plUsd)), address(authority), 6));
        sPlUsd = StakedPipelineUSD(address(new ERC1967Proxy(address(implementation), data)));

        PipelinePocket pocketImplementation = new PipelinePocket();
        bytes memory pocketData = abi.encodeCall(PipelinePocket.initialize, (address(authority), address(sPlUsd)));
        pocket = PipelinePocket(address(new ERC1967Proxy(address(pocketImplementation), pocketData)));

        vm.prank(admin);
        sPlUsd.setPocket(address(pocket));
    }

    function _setUpMinterContract() private {
        PipelineMinter implementation = new PipelineMinter();
        bytes memory data = abi.encodeCall(
            PipelineMinter.initialize,
            (
                address(authority),
                address(sPlUsd),
                address(loanRegistry),
                treasury,
                address(dealTokenFactory),
                address(pocket),
                address(usdc),
                minterRateLimitConfig
            )
        );
        minter = PipelineMinter(address(new ERC1967Proxy(address(implementation), data)));
        minterReader = new PipelineMinterReader(address(minter));

        vm.prank(admin);
        sPlUsd.setMinter(address(minter));
    }

    function _setUpSecurityRegistry() private {
        PipelineSecurityRecordNft nftImplementation = new PipelineSecurityRecordNft();
        bytes memory nftData = abi.encodeCall(PipelineSecurityRecordNft.initialize, (address(authority)));
        securityRecordNft = PipelineSecurityRecordNft(address(new ERC1967Proxy(address(nftImplementation), nftData)));

        PipelineSecurityRegistry implementation = new PipelineSecurityRegistry();
        bytes memory data = abi.encodeCall(
            PipelineSecurityRegistry.initialize, (address(authority), address(loanRegistry), address(securityRecordNft))
        );
        securityRegistry = PipelineSecurityRegistry(address(new ERC1967Proxy(address(implementation), data)));

        securityRegistryReader = new PipelineSecurityRegistryReader(address(securityRegistry));

        vm.prank(admin);
        securityRecordNft.setSecurityRegistry(address(securityRegistry));

        uint64 roleId = uint64(bytes8(keccak256("SECURITY_AGENT")));

        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = SecurityRegistryUpgradeable.register.selector;
        selectors[1] = SecurityRegistryUpgradeable.perfect.selector;
        selectors[2] = SecurityRegistryUpgradeable.handover.selector;
        selectors[3] = SecurityRegistryUpgradeable.attest.selector;
        selectors[4] = SecurityRegistryUpgradeable.release.selector;
        selectors[5] = SecurityRegistryUpgradeable.payDown.selector;
        selectors[6] = SecurityRegistryUpgradeable.reportMandateBreach.selector;
        selectors[7] = SecurityRegistryUpgradeable.startEnforcement.selector;
        selectors[8] = SecurityRegistryUpgradeable.markEnforced.selector;

        vm.startPrank(admin);
        authority.grantRole(roleId, securityAgent, 0);
        authority.setTargetFunctionRole(address(securityRegistry), selectors, roleId);
        vm.stopPrank();

        selectors = new bytes4[](1);
        selectors[0] = PipelineSecurityRecordNft.addDoc.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(securityRecordNft), selectors, roleId);

        roleId = uint64(bytes8(keccak256("SECURITY_RISK_COUNCIL")));

        selectors = new bytes4[](4);
        selectors[0] = SecurityRegistryUpgradeable.setTerms.selector;
        selectors[1] = SecurityRegistryUpgradeable.releaseWithConsent.selector;
        selectors[2] = SecurityRegistryUpgradeable.resolveFlag.selector;
        selectors[3] = SecurityRegistryUpgradeable.cancelEnforcement.selector;

        vm.startPrank(admin);
        authority.grantRole(roleId, securityRiskCouncil, 0);
        authority.setTargetFunctionRole(address(securityRegistry), selectors, roleId);
        vm.stopPrank();

        selectors = new bytes4[](1);
        selectors[0] = PipelineSecurityRecordNft.setInspectors.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(securityRecordNft), selectors, roleId);

        roleId = uint64(bytes8(keccak256("SECURITY_VALUER")));

        selectors = new bytes4[](1);
        selectors[0] = SecurityRegistryUpgradeable.revalue.selector;

        vm.startPrank(admin);
        authority.grantRole(roleId, securityValuer, 0);
        authority.setTargetFunctionRole(address(securityRegistry), selectors, roleId);
        vm.stopPrank();

        roleId = uint64(bytes8(keccak256("SECURITY_INSPECTION_OPERATOR")));

        selectors = new bytes4[](1);
        selectors[0] = PipelineSecurityRecordNft.recordInspection.selector;

        vm.startPrank(admin);
        authority.grantRole(roleId, securityInspectionOperator, 0);
        authority.setTargetFunctionRole(address(securityRecordNft), selectors, roleId);
        vm.stopPrank();

        roleId = uint64(bytes8(keccak256("SECURITY_TRUSTEE")));

        selectors = new bytes4[](1);
        selectors[0] = SecurityRegistryUpgradeable.recordExtensionConsent.selector;

        vm.startPrank(admin);
        authority.grantRole(roleId, securityTrustee, 0);
        authority.setTargetFunctionRole(address(securityRegistry), selectors, roleId);
        vm.stopPrank();
    }

    function _setUpDealTokenFactory() private {
        dealTokenBeacon = new UpgradeableBeacon(address(new DealToken()), address(authority));
        PipelineDealTokenFactory implementation = new PipelineDealTokenFactory();
        bytes memory data = abi.encodeCall(
            PipelineDealTokenFactory.initialize, (address(authority), address(loanRegistry), address(dealTokenBeacon))
        );
        dealTokenFactory = PipelineDealTokenFactory(address(new ERC1967Proxy(address(implementation), data)));

        vm.prank(admin);
        loanRegistry.setDealTokenFactory(address(dealTokenFactory));

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = DealTokenFactoryUpgradeable.registerDeal.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(
            address(dealTokenFactory), selectors, uint64(bytes8(keccak256("LOAN_REGISTRY_MANAGER")))
        );
    }

    function _setUpDepositManager() private {
        PipelineDepositManager implementation = new PipelineDepositManager();
        bytes memory data = abi.encodeWithSelector(
            PipelineDepositManager.initialize.selector,
            authority,
            depositVerifier,
            custodian,
            usdc,
            plUsd,
            minDeposit,
            rateLimitConfigDefault
        );
        depositManager = PipelineDepositManager(address(new ERC1967Proxy(address(implementation), data)));

        uint64 roleId = uint64(bytes8(keccak256("MINTER")));

        vm.prank(admin);
        authority.grantRole(roleId, address(depositManager), 0);

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = PipelineUSD.mint.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(plUsd), selectors, roleId);
    }

    function _setupWithdrawalQueue() private {
        PipelineWithdrawalQueue implementation = new PipelineWithdrawalQueue();
        bytes memory data = abi.encodeWithSelector(
            PipelineWithdrawalQueue.initialize.selector,
            address(authority),
            withdrawalVerifier,
            address(plUsd),
            address(usdc),
            tokenHolder
        );
        withdrawalQueue = PipelineWithdrawalQueue(address(new ERC1967Proxy(address(implementation), data)));

        vm.prank(whitelistAdmin);
        whitelistRegistry.allow(address(withdrawalQueue));

        uint64 roleId = uint64(bytes8(keccak256("BURNER")));

        vm.prank(admin);
        authority.grantRole(roleId, address(withdrawalQueue), 0);

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = PipelineUSD.burn.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(plUsd), selectors, roleId);
    }

    function _setupLoanRegistry() private {
        PipelineLoanRegistry implementation = new PipelineLoanRegistry();
        bytes memory data = abi.encodeCall(
            PipelineLoanRegistry.initialize,
            (address(authority), "Loan registry name", "Loan registry symbol", address(sPlUsd), address(pocket))
        );
        loanRegistry = PipelineLoanRegistry(address(new ERC1967Proxy(address(implementation), data)));
        loanRegistryReader = new PipelineLoanRegistryReader(address(loanRegistry));

        vm.startPrank(admin);
        loanRegistry.setCapitalWallet(capitalWallet);
        loanRegistry.setMaxFeeBps(maxFeeBps);
        loanRegistry.setMaxResidual(maxResidual);
        pocket.setLoanRegistry(address(loanRegistry));
        vm.stopPrank();
    }

    function _setUpPauser() private {
        uint64 roleId = uint64(bytes8(keccak256("PAUSER_ROLE")));

        vm.prank(admin);
        authority.grantRole(roleId, pauser, 0);

        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = PipelineUSD.pause.selector;
        selectors[1] = PipelineUSD.unpause.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(plUsd), selectors, roleId);

        selectors[0] = StakedPipelineUSD.pause.selector;
        selectors[1] = StakedPipelineUSD.unpause.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(sPlUsd), selectors, roleId);

        selectors[0] = PipelinePocket.pause.selector;
        selectors[1] = PipelinePocket.unpause.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(pocket), selectors, roleId);

        selectors[0] = SecurityRegistryUpgradeable.pause.selector;
        selectors[1] = SecurityRegistryUpgradeable.unpause.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(securityRegistry), selectors, roleId);
    }

    function _setUpUpgrader() private {
        uint64 roleId = uint64(bytes8(keccak256("UPGRADER_ROLE")));

        vm.prank(admin);
        authority.grantRole(roleId, upgrader, 0);

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = UUPSUpgradeable.upgradeToAndCall.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(plUsd), selectors, roleId);

        vm.prank(admin);
        authority.setTargetFunctionRole(address(sPlUsd), selectors, roleId);

        vm.prank(admin);
        authority.setTargetFunctionRole(address(whitelistRegistry), selectors, roleId);

        vm.prank(admin);
        authority.setTargetFunctionRole(address(depositManager), selectors, roleId);

        vm.prank(admin);
        authority.setTargetFunctionRole(address(withdrawalQueue), selectors, roleId);

        vm.prank(admin);
        authority.setTargetFunctionRole(address(loanRegistry), selectors, roleId);

        vm.prank(admin);
        authority.setTargetFunctionRole(address(pocket), selectors, roleId);

        vm.prank(admin);
        authority.setTargetFunctionRole(address(minter), selectors, roleId);

        vm.prank(admin);
        authority.setTargetFunctionRole(address(securityRegistry), selectors, roleId);

        vm.prank(admin);
        authority.setTargetFunctionRole(address(securityRecordNft), selectors, roleId);

        vm.prank(admin);
        authority.setTargetFunctionRole(address(dealTokenFactory), selectors, roleId);
    }

    function _setUpWhitelistAdmin() private {
        uint64 roleId = uint64(bytes8(keccak256("WHITELIST_ADMIN_ROLE")));

        vm.prank(admin);
        authority.grantRole(roleId, whitelistAdmin, 0);

        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = WhitelistAccessUpgradeable.allow.selector;
        selectors[1] = WhitelistAccessUpgradeable.disallow.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(whitelistRegistry), selectors, roleId);

        selectors[0] = PipelineUSD.enableWhitelist.selector;
        selectors[1] = PipelineUSD.disableWhitelist.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(plUsd), selectors, roleId);
    }

    function _setUpDepositManagerAdmin() private {
        uint64 roleId = uint64(bytes8(keccak256("DEPOSIT_MANAGER_ADMIN")));
        vm.prank(admin);
        authority.grantRole(roleId, depositManagerAdmin, 0);

        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = DepositManagerUpgradeable.setMinDeposit.selector;
        selectors[1] = DepositManagerUpgradeable.setCustodian.selector;
        selectors[2] = DepositManagerUpgradeable.setVerifier.selector;
        selectors[3] = DepositManagerUpgradeable.pause.selector;
        selectors[4] = DepositManagerUpgradeable.unpause.selector;
        selectors[5] = RateLimiterUpgradeable.increaseTxLimit.selector;
        selectors[6] = RateLimiterUpgradeable.decreaseTxLimit.selector;
        selectors[7] = RateLimiterUpgradeable.increaseWindowLimit.selector;
        selectors[8] = RateLimiterUpgradeable.decreaseWindowLimit.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(depositManager), selectors, roleId);
    }

    function _setUpQueueManager() private {
        uint64 roleId = uint64(bytes8(keccak256("WITHDRAWAL_QUEUE_MANAGER_ROLE")));

        vm.prank(admin);
        authority.grantRole(roleId, queueManager, 0);

        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = WithdrawalQueueUpgradeable.setAssetHolder.selector;
        selectors[1] = WithdrawalQueueShutdownUpgradeable.setRate.selector;
        selectors[2] = WithdrawalQueueShutdownUpgradeable.setVerifier.selector;
        selectors[3] = WithdrawalQueueShutdownUpgradeable.pause.selector;
        selectors[4] = WithdrawalQueueShutdownUpgradeable.unpause.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(withdrawalQueue), selectors, roleId);
    }

    function _setupLoanRegistryManager() private {
        uint64 roleId = uint64(bytes8(keccak256("LOAN_REGISTRY_MANAGER")));

        vm.prank(admin);
        authority.grantRole(roleId, loanRegistryManager, 0);

        bytes4[] memory selectors = new bytes4[](12);
        selectors[0] = PipelineLoanRegistry.drawLoan.selector;
        selectors[1] = PipelineLoanRegistry.updateMutable.selector;
        selectors[2] = PipelineLoanRegistry.rollover.selector;
        selectors[3] = PipelineLoanRegistry.amendEconomics.selector;
        selectors[4] = PipelineLoanRegistry.setDefault.selector;
        selectors[5] = PipelineLoanRegistry.writeDown.selector;
        selectors[6] = PipelineLoanRegistry.adjustInterest.selector;
        selectors[7] = PipelineLoanRegistry.cure.selector;
        selectors[8] = PipelineLoanRegistry.closeLoan.selector;
        selectors[9] = PipelineLoanRegistry.closeDefaulted.selector;
        selectors[10] = PipelineLoanRegistry.pause.selector;
        selectors[11] = PipelineLoanRegistry.unpause.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(loanRegistry), selectors, roleId);
    }

    function _setUpPlUsdHolders() private {
        vm.startPrank(whitelistAdmin);
        whitelistRegistry.allow(address(sPlUsd));
        whitelistRegistry.allow(address(pocket));
        whitelistRegistry.allow(address(minter));
        whitelistRegistry.allow(treasury);
        vm.stopPrank();
    }

    function _setUpMinter() private {
        uint64 roleId = uint64(bytes8(keccak256("PIPELINE_MINTER")));

        vm.prank(admin);
        authority.grantRole(roleId, address(minter), 0);

        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = PipelineLoanRegistry.disburse.selector;
        selectors[1] = PipelineLoanRegistry.undisburse.selector;
        selectors[2] = PipelineLoanRegistry.recordPayment.selector;
        selectors[3] = PipelineLoanRegistry.unrecordPayment.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(loanRegistry), selectors, roleId);

        selectors = new bytes4[](1);
        selectors[0] = StakedPipelineUSD.pull.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(sPlUsd), selectors, roleId);

        selectors = new bytes4[](3);
        selectors[0] = PipelinePocket.release.selector;
        selectors[1] = PipelinePocket.unrelease.selector;
        selectors[2] = PipelinePocket.cover.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(pocket), selectors, roleId);

        selectors = new bytes4[](1);
        selectors[0] = PipelineUSD.mint.selector;
        roleId = uint64(bytes8(keccak256("MINTER")));

        vm.startPrank(admin);
        authority.grantRole(roleId, address(minter), 0);
        authority.setTargetFunctionRole(address(plUsd), selectors, roleId);
        vm.stopPrank();

        selectors[0] = PipelineUSD.burn.selector;
        roleId = uint64(bytes8(keccak256("BURNER")));

        vm.startPrank(admin);
        authority.grantRole(roleId, address(minter), 0);
        authority.setTargetFunctionRole(address(plUsd), selectors, roleId);
        vm.stopPrank();
    }

    function _setUpMinterOperators() private {
        uint64 roleId = uint64(bytes8(keccak256("MINT_CALLER")));

        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = MinterUpgradeable.recordWireIn.selector;
        selectors[1] = MinterUpgradeable.repay.selector;
        selectors[2] = MinterUpgradeable.mintYield.selector;
        selectors[3] = MinterUpgradeable.mintPocketInterest.selector;

        vm.startPrank(admin);
        authority.grantRole(roleId, mintCaller, 0);
        authority.setTargetFunctionRole(address(minter), selectors, roleId);
        vm.stopPrank();

        roleId = uint64(bytes8(keccak256("MINTER_OPS")));

        selectors = new bytes4[](14);
        selectors[0] = MinterUpgradeable.assignWireIn.selector;
        selectors[1] = MinterUpgradeable.returnWireIn.selector;
        selectors[2] = MinterUpgradeable.disburse.selector;
        selectors[3] = MinterUpgradeable.reverseDisburse.selector;
        selectors[4] = MinterUpgradeable.reverseRepay.selector;
        selectors[5] = MinterUpgradeable.settleWireOut.selector;
        selectors[6] = MinterUpgradeable.cancelWireOut.selector;
        selectors[7] = MinterUpgradeable.openRamp.selector;
        selectors[8] = MinterUpgradeable.closeRamp.selector;
        selectors[9] = MinterUpgradeable.recordExpense.selector;
        selectors[10] = MinterUpgradeable.recordCorrection.selector;
        selectors[11] = MinterUpgradeable.correctVaultMint.selector;
        selectors[12] = MinterUpgradeable.pause.selector;
        selectors[13] = MinterUpgradeable.unpause.selector;

        vm.startPrank(admin);
        authority.grantRole(roleId, minterOps, 0);
        authority.setTargetFunctionRole(address(minter), selectors, roleId);
        vm.stopPrank();
    }

    function _setUpYieldCustodians() private {
        address[] memory custodians = new address[](1);
        custodians[0] = yieldCustody;

        vm.startPrank(admin);
        minter.setYieldCustodians(yieldSource, yieldCustody);
        minter.setCustodians(custodians);
        vm.stopPrank();

        vm.prank(yieldSource);
        usdc.approve(address(minter), type(uint256).max);
    }

    function _mintYield(uint256 amount) internal {
        deal(address(usdc), yieldSource, usdc.balanceOf(yieldSource) + amount);

        vm.prank(mintCaller);
        minter.mintYield(amount, keccak256(abi.encode("yield", ++yieldBookings)));
    }

    function _setUpLoanRegistryRole() private {
        uint64 roleId = uint64(bytes8(keccak256("LOAN_REGISTRY")));

        vm.prank(admin);
        authority.grantRole(roleId, address(loanRegistry), 0);

        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = StakedPipelineUSD.carveOut.selector;
        selectors[1] = StakedPipelineUSD.carveOutReversal.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(sPlUsd), selectors, roleId);

        selectors = new bytes4[](1);
        selectors[0] = PipelinePocket.burn.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(pocket), selectors, roleId);
    }

    function _setUpStakedPlUsdRole() private {
        uint64 roleId = uint64(bytes8(keccak256("STAKED_PLUSD")));

        vm.prank(admin);
        authority.grantRole(roleId, address(sPlUsd), 0);

        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = PipelinePocket.open.selector;
        selectors[1] = PipelinePocket.openReversal.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(pocket), selectors, roleId);

        selectors = new bytes4[](1);
        selectors[0] = MinterUpgradeable.releaseForCarveOut.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(minter), selectors, roleId);

        roleId = uint64(bytes8(keccak256("BURNER")));

        vm.prank(admin);
        authority.grantRole(roleId, address(pocket), 0);

        selectors[0] = PipelineUSD.burn.selector;

        vm.prank(admin);
        authority.setTargetFunctionRole(address(plUsd), selectors, roleId);
    }
}
