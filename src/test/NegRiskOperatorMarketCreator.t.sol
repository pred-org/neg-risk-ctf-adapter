// SPDX-License-Identifier: MIT
pragma solidity ^0.8.15;

import {TestHelper} from "../dev/TestHelper.sol";
import {NegRiskAdapter} from "src/NegRiskAdapter.sol";
import {DeployLib} from "src/dev/libraries/DeployLib.sol";
import {USDC} from "src/test/mock/USDC.sol";
import {IConditionalTokens} from "src/interfaces/IConditionalTokens.sol";
import {NegRiskOperator, INegRiskOperatorEE} from "src/NegRiskOperator.sol";
import {IMarketCreatorAuthEE} from "src/modules/interfaces/IMarketCreatorAuth.sol";

/// @notice Preparing markets and questions on the operator needs the market creator role; the role grants nothing
/// else. `alice` is the admin; `creator` is a separate market creation wallet.
contract NegRiskOperatorMarketCreatorTest is TestHelper, INegRiskOperatorEE, IMarketCreatorAuthEE {
    NegRiskAdapter nrAdapter;
    NegRiskOperator nrOperator;
    address oracle;
    address creator;

    function setUp() public {
        oracle = vm.createWallet("oracle").addr;
        creator = vm.createWallet("creator").addr;
        IConditionalTokens ctf = IConditionalTokens(DeployLib.deployConditionalTokens());
        nrAdapter = new NegRiskAdapter(address(ctf), address(new USDC()), vm.createWallet("vault").addr);
        vm.startPrank(alice);
        nrOperator = new NegRiskOperator(address(nrAdapter));
        nrOperator.setOracle(oracle);
        vm.stopPrank();
    }

    function test_admin_addsAndRemovesCreator() public {
        vm.expectEmit(true, true, false, false, address(nrOperator));
        emit NewMarketCreator(creator, alice);
        vm.prank(alice);
        nrOperator.addMarketCreator(creator);
        assertTrue(nrOperator.isMarketCreator(creator), "added");
        assertEq(nrOperator.marketCreators(creator), 1, "stored");

        vm.expectEmit(true, true, false, false, address(nrOperator));
        emit RemovedMarketCreator(creator, alice);
        vm.prank(alice);
        nrOperator.removeMarketCreator(creator);
        assertFalse(nrOperator.isMarketCreator(creator), "removed");
    }

    function test_nonAdmin_cannotManageCreators() public {
        _addCreator();
        vm.startPrank(creator);
        vm.expectRevert(NotAdmin.selector);
        nrOperator.addMarketCreator(brian);
        vm.expectRevert(NotAdmin.selector);
        nrOperator.removeMarketCreator(creator);
        vm.stopPrank();
    }

    function test_addZeroCreator_reverts() public {
        vm.expectRevert(InvalidMarketCreator.selector);
        vm.prank(alice);
        nrOperator.addMarketCreator(address(0));
    }

    function test_creator_canPrepareMarketAndQuestion() public {
        _addCreator();
        vm.startPrank(creator);
        bytes32 marketId = nrOperator.prepareMarket(0, "market");
        bytes32 questionId = nrOperator.prepareQuestion(marketId, "question", bytes32(uint256(1)));
        vm.stopPrank();
        assertEq(nrOperator.questionIds(bytes32(uint256(1))), questionId, "question prepared");
    }

    /// No admin bypass: an admin without the creator role can't prepare markets or questions
    function test_admin_cannotPrepare() public {
        _addCreator();
        vm.prank(creator);
        bytes32 marketId = nrOperator.prepareMarket(0, "market");

        vm.startPrank(alice);
        vm.expectRevert(NotMarketCreator.selector);
        nrOperator.prepareMarket(0, "another market");
        vm.expectRevert(NotMarketCreator.selector);
        nrOperator.prepareQuestion(marketId, "question", bytes32(uint256(1)));
        vm.stopPrank();
    }

    /// The creator role grants nothing else: oracle setup, flagging, emergency resolution, admin management and
    /// reporting all revert for it
    function test_creator_cannotAdmin() public {
        _addCreator();
        vm.startPrank(creator);
        bytes32 marketId = nrOperator.prepareMarket(0, "market");
        bytes32 questionId = nrOperator.prepareQuestion(marketId, "question", bytes32(uint256(1)));
        vm.expectRevert(NotAdmin.selector);
        nrOperator.setOracle(creator);
        vm.expectRevert(NotAdmin.selector);
        nrOperator.flagQuestion(questionId);
        vm.expectRevert(NotAdmin.selector);
        nrOperator.unflagQuestion(questionId);
        vm.expectRevert(NotAdmin.selector);
        nrOperator.emergencyResolveQuestion(questionId, true);
        vm.expectRevert(NotAdmin.selector);
        nrOperator.addAdmin(creator);
        vm.expectRevert(NotAdmin.selector);
        nrOperator.removeAdmin(alice);
        vm.expectRevert(NotAdmin.selector);
        nrOperator.addMarketCreator(brian);
        vm.expectRevert(OnlyOracle.selector);
        nrOperator.reportPayouts(bytes32(uint256(1)), new uint256[](2));
        vm.stopPrank();
        assertFalse(nrOperator.isAdmin(creator), "not an admin");
    }

    /// A removed creator is blocked at once; markets and questions it prepared earlier stay and still resolve
    function test_removedCreator_cannotPrepare() public {
        _addCreator();
        bytes32 requestId = bytes32(uint256(7));
        vm.startPrank(creator);
        bytes32 marketId = nrOperator.prepareMarket(0, "market");
        bytes32 questionId = nrOperator.prepareQuestion(marketId, "question", requestId);
        vm.stopPrank();

        vm.prank(alice);
        nrOperator.removeMarketCreator(creator);
        vm.startPrank(creator);
        vm.expectRevert(NotMarketCreator.selector);
        nrOperator.prepareMarket(0, "another market");
        vm.expectRevert(NotMarketCreator.selector);
        nrOperator.prepareQuestion(marketId, "question", bytes32(uint256(1)));
        vm.stopPrank();
        assertEq(nrAdapter.getOracle(marketId), address(nrOperator), "earlier market stays");

        // The earlier question still reports and resolves
        uint256[] memory payouts = new uint256[](2);
        payouts[0] = 1_000_000;
        vm.prank(oracle);
        nrOperator.reportPayouts(requestId, payouts);
        nrOperator.resolveQuestion(questionId);
        assertEq(nrAdapter.getReportedCount(marketId), 1, "earlier question resolved");
        assertTrue(nrAdapter.getDetermined(marketId), "market determined");
    }

    function _addCreator() internal {
        vm.prank(alice);
        nrOperator.addMarketCreator(creator);
    }
}
