// SPDX-License-Identifier: MIT
pragma solidity ^0.8.15;

import {NegRiskAdapter_SetUp} from "src/test/NegRiskAdapter/NegRiskAdapterSetUp.sol";
import {IAuthEE} from "lib/ctf-exchange/src/exchange/interfaces/IAuth.sol";

/// @notice setPrepared (the last step of creating a neg-risk market) needs the market creator role, and the role grants
/// nothing else on the adapter
contract NegRiskAdapter_MarketCreator_Test is NegRiskAdapter_SetUp {
    address creator;
    bytes32 marketId;

    function setUp() public override {
        super.setUp();
        creator = vm.createWallet("creator").addr;
        vm.prank(oracle);
        marketId = nrAdapter.prepareMarket(0, "market");
    }

    function test_creator_canSetPrepared() public {
        vm.prank(admin);
        nrAdapter.addMarketCreator(creator);
        vm.prank(creator);
        nrAdapter.setPrepared(marketId);
        assertTrue(nrAdapter.getPrepared(marketId), "prepared");
    }

    /// No admin bypass: an admin without the creator role can't set a market prepared
    function test_admin_cannotSetPrepared() public {
        vm.expectRevert(IAuthEE.NotMarketCreator.selector);
        vm.prank(admin);
        nrAdapter.setPrepared(marketId);
    }

    /// The creator role grants nothing else: every admin and operator function reverts for it
    function test_creator_cannotAdmin() public {
        vm.prank(admin);
        nrAdapter.addMarketCreator(creator);
        vm.startPrank(creator);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        nrAdapter.addAdmin(creator);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        nrAdapter.removeAdmin(admin);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        nrAdapter.addOperator(creator);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        nrAdapter.removeOperator(admin);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        nrAdapter.addMarketCreator(address(1));
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        nrAdapter.removeMarketCreator(creator);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        nrAdapter.safeTransferFrom(admin, creator, 1, 1, "");
        vm.expectRevert(IAuthEE.NotOperator.selector);
        nrAdapter.mergePositionsOperator(bytes32(0), 1, creator);
        vm.stopPrank();
    }

    function test_removedCreator_cannotSetPrepared() public {
        vm.startPrank(admin);
        nrAdapter.addMarketCreator(creator);
        nrAdapter.removeMarketCreator(creator);
        vm.stopPrank();
        vm.expectRevert(IAuthEE.NotMarketCreator.selector);
        vm.prank(creator);
        nrAdapter.setPrepared(marketId);
    }
}
