// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {ICrossMatchingAdapter} from "src/interfaces/ICrossMatchingAdapter.sol";
import {OrderIntent} from "lib/ctf-exchange/src/exchange/libraries/OrderStructs.sol";
import {IAuthEE} from "lib/ctf-exchange/src/exchange/interfaces/IAuth.sol";

/// @notice One market creator wallet runs the whole creation flow, with no admin call in between, and the market it
/// creates trades
contract CrossMatchingAdapterMarketCreatorTest is CrossMatchingAdapterTestBase {
    function test_creationFlow_creatorOnly_endToEnd() public {
        // The admin grants the creator role once on each contract (roles are per contract)
        address creator = makeAddr("creator");
        negRiskOperator.addMarketCreator(creator);
        negRiskAdapter.addMarketCreator(creator);
        ctfExchange.addMarketCreator(creator);

        // The creator: market, three questions, their tokens on the exchange, and setPrepared
        vm.startPrank(creator);
        bytes32 newMarket = negRiskOperator.prepareMarket(0, "Creator Market");
        bytes32[3] memory q;
        for (uint256 i = 0; i < 3; i++) {
            q[i] = negRiskOperator.prepareQuestion(
                newMarket, abi.encodePacked("Creator Question ", i), bytes32(uint256(101 + i))
            );
            ctfExchange.registerToken(
                negRiskAdapter.getPositionId(q[i], true),
                negRiskAdapter.getPositionId(q[i], false),
                negRiskAdapter.getConditionId(q[i]),
                q[i]
            );
        }
        negRiskAdapter.setPrepared(newMarket);
        vm.stopPrank();

        // A LONG cross-match on the new market settles: YES0 at 0.40 against YES1 and YES2 at 0.30
        CrossMatch memory m;
        uint256 takerMaking;
        (m.taker, takerMaking) = _participant(Leg(0, q[0], true, true, 0.40e6, 1e6));
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](2);
        m.makers[0].makerFillAmounts = new uint256[](2);
        m.makers[0].makerFeeAmounts = new uint256[](2);
        (m.makers[0].orders[0], m.makers[0].makerFillAmounts[0]) = _participant(Leg(1, q[1], true, true, 0.30e6, 1e6));
        (m.makers[0].orders[1], m.makers[0].makerFillAmounts[1]) = _participant(Leg(2, q[2], true, true, 0.30e6, 1e6));

        uint256 sharesBefore = ctf.balanceOf(user1, m.taker.tokenId);
        adapter.hybridMatchOrders(newMarket, m.taker, m.makers, _single(takerMaking), _single(0), 0);
        assertEq(ctf.balanceOf(user1, m.taker.tokenId) - sharesBefore, 1e6, "the creator's market trades");
    }

    /// CrossMatchingAdapter inherits the creator role from the exchange Auth but gates nothing with it: a creator there
    /// is refused every admin and operator function
    function test_crossMatchingAdapter_creatorRoleGatesNothing() public {
        address creator = makeAddr("creator");
        adapter.addMarketCreator(creator);
        OrderIntent memory none;

        vm.startPrank(creator);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        adapter.setFeeReceiver(creator);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        adapter.addAdmin(creator);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        adapter.removeAdmin(address(this));
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        adapter.addOperator(creator);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        adapter.removeOperator(address(this));
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        adapter.addMarketCreator(address(1));
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        adapter.removeMarketCreator(creator);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        adapter.renounceAdminRole();
        vm.expectRevert(IAuthEE.NotOperator.selector);
        adapter.renounceOperatorRole();
        vm.expectRevert(IAuthEE.NotOperator.selector);
        adapter.hybridMatchOrders(
            bytes32(0), none, new ICrossMatchingAdapter.MakerOrder[](0), new uint256[](0), new uint256[](0), 0
        );
        vm.stopPrank();
    }
}
