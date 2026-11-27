// SPDX-License-Identifier: MIT
pragma solidity ^0.8.15;

import {TestHelper, console} from "src/dev/TestHelper.sol";

import {NegRiskAdapter, INegRiskAdapterEE} from "src/NegRiskAdapter.sol";
import {NegRiskOperator, INegRiskOperatorEE} from "src/NegRiskOperator.sol";
import {WrappedCollateral} from "src/WrappedCollateral.sol";
import {DeployLib} from "src/dev/libraries/DeployLib.sol";
import {USDC} from "src/test/mock/USDC.sol";
import {IConditionalTokens} from "src/interfaces/IConditionalTokens.sol";
import {IUmaCtfAdapter} from "src/interfaces/IUmaCtfAdapter.sol";
import {Finder} from "src/test/mock/Finder.sol";
import {CollateralWhitelist} from "src/test/mock/CollateralWhitelist.sol";
import {OptimisticOracleV2} from "src/test/mock/OptimisticOracleV2.sol";

contract IntegrationTest is TestHelper {
    NegRiskAdapter nrAdapter;
    NegRiskOperator nrOperator;
    IUmaCtfAdapter umaCtfAdapter;
    OptimisticOracleV2 optimisticOracle;

    USDC usdc;
    WrappedCollateral wcol;
    IConditionalTokens ctf;
    address vault;
    address admin;

    function setUp() public virtual {
        vault = vm.createWallet("vault").addr;
        admin = vm.createWallet("admin").addr;

        ctf = IConditionalTokens(DeployLib.deployConditionalTokens());
        usdc = new USDC();

        nrAdapter = new NegRiskAdapter(address(ctf), address(usdc), vault);
        wcol = nrAdapter.wcol();

        CollateralWhitelist collateralWhitelist = new CollateralWhitelist();
        optimisticOracle = new OptimisticOracleV2();

        Finder finder = new Finder(address(optimisticOracle), address(collateralWhitelist));

        vm.prank(admin);
        nrOperator = new NegRiskOperator(address(nrAdapter));

        umaCtfAdapter = IUmaCtfAdapter(DeployLib.deployUmaCtfAdapter(address(nrOperator), address(finder)));

        vm.prank(admin);
        nrOperator.setOracle(address(umaCtfAdapter));

        // preparing markets and questions takes the market creator role
        vm.prank(admin);
        nrOperator.addMarketCreator(admin);
    }

    function test_initialize() public {
        bytes memory ancillaryData = new bytes(100);
        address rewardToken = address(usdc);
        uint256 reward = 1_000_000;
        uint256 proposalBond = 5_000_000;
        uint256 liveness = 100;

        vm.startPrank(brian);
        usdc.mint(brian, reward);
        usdc.approve(address(umaCtfAdapter), reward);
        bytes32 requestId = umaCtfAdapter.initialize(ancillaryData, rewardToken, reward, proposalBond, liveness);

        assertNotEq(requestId, bytes32(0));
    }

    function test_initializeAndPrepare() public {
        bytes memory data = new bytes(100);
        uint256 feeBips = 0;

        vm.prank(admin);
        bytes32 marketId = nrOperator.prepareMarket(feeBips, data);

        address rewardToken = address(usdc);
        uint256 reward = 1_000_000;
        uint256 proposalBond = 5_000_000;
        uint256 liveness = 100;

        vm.startPrank(brian);
        usdc.mint(brian, reward);
        usdc.approve(address(umaCtfAdapter), reward);
        bytes32 requestId = umaCtfAdapter.initialize(data, rewardToken, reward, proposalBond, liveness);

        vm.stopPrank();

        vm.prank(admin);
        nrOperator.prepareQuestion(marketId, data, requestId);
    }

    /// The UMA adapter reports [1,0] / [0,1]; the operator takes only the TrustedCtfAdapter's 1_000_000 scale, so
    /// the UMA result is rejected and the question stays unreported
    function test_initializePrepare_umaResultRejected() public {
        bytes memory data = new bytes(100);
        uint256 feeBips = 0;

        vm.prank(admin);
        bytes32 marketId = nrOperator.prepareMarket(feeBips, data);

        address rewardToken = address(usdc);
        uint256 reward = 1_000_000;
        uint256 proposalBond = 5_000_000;
        uint256 liveness = 100;

        vm.startPrank(brian);
        usdc.mint(brian, reward);
        usdc.approve(address(umaCtfAdapter), reward);
        bytes32 requestId = umaCtfAdapter.initialize(data, rewardToken, reward, proposalBond, liveness);

        vm.stopPrank();

        // prepare dummy question
        vm.prank(admin);
        nrOperator.prepareQuestion(marketId, data, bytes32(0));

        // prepare the question to resolve, index 1
        vm.prank(admin);
        bytes32 questionId = nrOperator.prepareQuestion(marketId, data, requestId);

        // yes
        optimisticOracle.setPrice(1 ether);

        vm.expectRevert(INegRiskOperatorEE.InvalidPayouts.selector);
        umaCtfAdapter.resolve(requestId);

        assertEq(nrOperator.reportedAt(questionId), 0);
        assertFalse(nrAdapter.getDetermined(marketId));
    }
}
