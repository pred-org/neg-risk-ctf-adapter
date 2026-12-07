// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {ICrossMatchingAdapter} from "src/interfaces/ICrossMatchingAdapter.sol";
import {OrderIntent} from "lib/ctf-exchange/src/exchange/libraries/OrderStructs.sol";

/// @notice Once a question of a market resolves YES the market is determined: every other question can only resolve
/// NO, but each stays open on the CTF until its own NO is reported. A cross group over those questions is rejected,
/// so buyers can't pay for YES that will pay nothing and a LONG split can't leave the winner's YES in the adapter.
contract CrossMatchingAdapterDeterminedMarketTest is CrossMatchingAdapterTestBase {
    bytes32[3] q;
    uint256[3] yes;
    uint256[3] no;

    /// @dev q0 is the base market's first question (request id 0); q1 and q2 use request ids 2 and 3
    function _resolve(uint256 i, bool outcome) internal {
        uint256[] memory payouts = new uint256[](2);
        payouts[outcome ? 0 : 1] = negRiskOperator.RESULT_DENOMINATOR();
        vm.prank(oracle);
        negRiskOperator.reportPayouts(bytes32(i == 0 ? 0 : i + 1), payouts);
        negRiskOperator.resolveQuestion(q[i]);
    }

    /// q0 resolves YES first, then a LONG group over the losers q1 and q2 (YES1 at 0.50, YES2 at 0.50)
    function test_longGroup_determinedMarket_reverts() public {
        (q, yes, no) = _threeQuestions();
        _resolve(0, true);
        assertTrue(negRiskAdapter.getDetermined(marketId), "market determined");

        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[1], 0, 0.50e6, 1e6, q[1], 0, _user1PK);
        m.makers = _group(_createAndSignOrder(user2, yes[2], 0, 0.50e6, 1e6, q[2], 0, _user2PK), 0.50e6);
        m.takerFillAmounts = _single(0.50e6);
        m.takerFeeAmounts = _single(0);

        uint256 u1 = usdc.balanceOf(user1);
        uint256 u2 = usdc.balanceOf(user2);
        vm.expectRevert(ICrossMatchingAdapter.MarketAlreadyDetermined.selector);
        _hybrid(adapter, m);
        assertEq(usdc.balanceOf(user1), u1, "taker not charged");
        assertEq(usdc.balanceOf(user2), u2, "maker not charged");
        assertEq(ctf.balanceOf(address(adapter), yes[0]), 0, "no winner YES left in the adapter");
    }

    /// q0 resolves YES first, then a SHORT group over q1 and q2 (sell YES1 at 0.50, sell YES2 at 0.50)
    function test_shortGroup_determinedMarket_reverts() public {
        (q, yes, no) = _threeQuestions();
        dealERC1155(address(ctf), user1, yes[1], 1e6);
        dealERC1155(address(ctf), user2, yes[2], 1e6);
        _backCtf(10e6);
        _resolve(0, true);

        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[1], 1, 1e6, 0.50e6, q[1], 1, _user1PK);
        m.makers = _group(_createAndSignOrder(user2, yes[2], 1, 1e6, 0.50e6, q[2], 1, _user2PK), 1e6);
        m.takerFillAmounts = _single(1e6);
        m.takerFeeAmounts = _single(0);

        vm.expectRevert(ICrossMatchingAdapter.MarketAlreadyDetermined.selector);
        _hybrid(adapter, m);
    }

    /// Control: q1 resolves NO only, so the market is not determined and a LONG group over q0 and q2 still settles
    function test_longGroup_questionResolvedNo_notDetermined_settles() public {
        (q, yes, no) = _threeQuestions();
        _resolve(1, false);
        assertFalse(negRiskAdapter.getDetermined(marketId), "not determined");

        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, 0.50e6, 1e6, q[0], 0, _user1PK);
        m.makers = _group(_createAndSignOrder(user2, yes[2], 0, 0.50e6, 1e6, q[2], 0, _user2PK), 0.50e6);
        m.takerFillAmounts = _single(0.50e6);
        m.takerFeeAmounts = _single(0);

        _hybrid(adapter, m);
        assertEq(ctf.balanceOf(user1, yes[0]), 1e6, "taker YES0");
        assertEq(ctf.balanceOf(user2, yes[2]), 1e6, "maker YES2");
    }

    function _group(OrderIntent memory maker, uint256 fill)
        internal
        pure
        returns (ICrossMatchingAdapter.MakerOrder[] memory g)
    {
        g = new ICrossMatchingAdapter.MakerOrder[](1);
        g[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        g[0].orders = new OrderIntent[](1);
        g[0].orders[0] = maker;
        g[0].makerFillAmounts = _single(fill);
        g[0].makerFeeAmounts = _single(0);
    }
}
