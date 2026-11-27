// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {ICrossMatchingAdapter} from "src/interfaces/ICrossMatchingAdapter.sol";
import {OrderIntent} from "lib/ctf-exchange/src/exchange/libraries/OrderStructs.sol";

/// @notice A cross-match's orders (taker included) must cover exactly the market's unresolved questions: one order
/// per unresolved question, none on a resolved question, none twice, none from another market.
contract CrossMatchingAdapterQuestionSetTest is CrossMatchingAdapterTestBase {
    /// 3 questions, question 2 resolved NO: questions 0 and 1 are unresolved
    function _marketWithQ2ResolvedNo() internal returns (bytes32[3] memory q, uint256[3] memory yes) {
        (q, yes,) = _threeQuestions();
        uint256[] memory no = new uint256[](2);
        no[1] = 1_000_000;
        vm.prank(oracle);
        negRiskOperator.reportPayouts(bytes32(uint256(3)), no);
        negRiskOperator.resolveQuestion(q[2]);
    }

    /// LONG: taker buys YES0, the only maker buys YES2 (resolved), nobody is on question 1
    function _longResolvedStandIn() internal returns (CrossMatch memory m, uint256[3] memory yes) {
        bytes32[3] memory q;
        (q, yes) = _marketWithQ2ResolvedNo();
        m.taker = _createAndSignOrder(user1, yes[0], 0, 0.40e6, 1e6, q[0], 0, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](1);
        m.makers[0].orders[0] = _createAndSignOrder(user2, yes[2], 0, 0.60e6, 1e6, q[2], 0, _user2PK);
        m.makers[0].makerFillAmounts = _single(0.60e6);
        m.makers[0].makerFeeAmounts = _single(0);
        m.takerFillAmounts = _single(0.40e6);
        m.takerFeeAmounts = _single(0);
    }

    function test_long_resolvedQuestionInPlaceOfMissing_reverts() public {
        (CrossMatch memory m,) = _longResolvedStandIn();
        vm.expectRevert(ICrossMatchingAdapter.MissingUnresolvedQuestion.selector);
        _hybrid(adapter, m);
    }

    /// SHORT: taker sells YES0 at 0.40, the only maker sells YES2 (resolved) at 0.30, nobody is on question 1
    function test_short_resolvedQuestionInPlaceOfMissing_reverts() public {
        (bytes32[3] memory q, uint256[3] memory yes) = _marketWithQ2ResolvedNo();
        dealERC1155(address(ctf), user1, yes[0], 5e6);
        dealERC1155(address(ctf), user2, yes[2], 5e6);
        _backCtf(10e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 1, 1e6, 0.40e6, q[0], 1, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](1);
        m.makers[0].orders[0] = _createAndSignOrder(user2, yes[2], 1, 1e6, 0.30e6, q[2], 1, _user2PK);
        m.makers[0].makerFillAmounts = _single(1e6);
        m.makers[0].makerFeeAmounts = _single(0);
        m.takerFillAmounts = _single(1e6);
        m.takerFeeAmounts = _single(0);

        vm.expectRevert(ICrossMatchingAdapter.MissingUnresolvedQuestion.selector);
        _hybrid(adapter, m);
    }

    /// Four orders on questions {0, 1, 1, 2} of an all-unresolved market: the set is covered, but question 1 twice
    function test_sameQuestionTwice_reverts() public {
        (bytes32[3] memory q, uint256[3] memory yes,) = _threeQuestions();
        (address user4, uint256 user4PK) = _fundedUser("user4");
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, 0.40e6, 1e6, q[0], 0, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](3);
        m.makers[0].orders[0] = _createAndSignOrder(user2, yes[1], 0, 0.30e6, 1e6, q[1], 0, _user2PK);
        m.makers[0].orders[1] = _createAndSignOrder(user3, yes[1], 0, 0.30e6, 1e6, q[1], 0, _user3PK);
        m.makers[0].orders[2] = _createAndSignOrder(user4, yes[2], 0, 0.30e6, 1e6, q[2], 0, user4PK);
        m.makers[0].makerFillAmounts = new uint256[](3);
        (m.makers[0].makerFillAmounts[0], m.makers[0].makerFillAmounts[1], m.makers[0].makerFillAmounts[2]) =
            (0.30e6, 0.30e6, 0.30e6);
        m.makers[0].makerFeeAmounts = new uint256[](3);
        m.takerFillAmounts = _single(0.40e6);
        m.takerFeeAmounts = _single(0);

        vm.expectRevert(ICrossMatchingAdapter.MissingUnresolvedQuestion.selector);
        _hybrid(adapter, m);
    }

    /// Three orders on questions {0, 1, 1}: the count matches the 3 unresolved questions, but question 2 is missing
    function test_sameQuestionTwice_questionMissing_reverts() public {
        CrossMatch memory m = _longTakerBuy(0.40e6);
        m.makers[0].orders[1] = _createAndSignOrder(
            user3, m.makers[0].orders[0].tokenId, 0, 0.30e6, 1e6, m.makers[0].orders[0].order.questionId, 0, _user3PK
        );

        vm.expectRevert(ICrossMatchingAdapter.MissingUnresolvedQuestion.selector);
        _hybrid(adapter, m);
    }

    /// A maker on question 2 of another market, in place of this market's question 2 (same index)
    function test_questionFromAnotherMarket_reverts() public {
        CrossMatch memory m = _longTakerBuy(0.40e6);
        bytes32 otherMarket = negRiskOperator.prepareMarket(0, "Other Market");
        bytes32 otherQ2;
        for (uint256 i = 0; i < 3; i++) {
            otherQ2 = negRiskOperator.prepareQuestion(otherMarket, bytes(abi.encodePacked("Other ", i)), bytes32(100 + i));
        }
        uint256 otherYes2 = negRiskAdapter.getPositionId(otherQ2, true);
        ctfExchange.registerToken(
            otherYes2, negRiskAdapter.getPositionId(otherQ2, false), negRiskAdapter.getConditionId(otherQ2), otherQ2
        );
        m.makers[0].orders[1] = _createAndSignOrder(user3, otherYes2, 0, 0.30e6, 1e6, otherQ2, 0, _user3PK);

        vm.expectRevert(ICrossMatchingAdapter.MissingUnresolvedQuestion.selector);
        _hybrid(adapter, m);
    }

    /// The taker (the LONG pivot) on resolved question 2, the maker on question 0, nobody on question 1
    function test_takerOnResolvedQuestion_reverts() public {
        (bytes32[3] memory q, uint256[3] memory yes) = _marketWithQ2ResolvedNo();
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[2], 0, 0.40e6, 1e6, q[2], 0, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](1);
        m.makers[0].orders[0] = _createAndSignOrder(user2, yes[0], 0, 0.60e6, 1e6, q[0], 0, _user2PK);
        m.makers[0].makerFillAmounts = _single(0.60e6);
        m.makers[0].makerFeeAmounts = _single(0);
        m.takerFillAmounts = _single(0.40e6);
        m.takerFeeAmounts = _single(0);

        vm.expectRevert(ICrossMatchingAdapter.MissingUnresolvedQuestion.selector);
        _hybrid(adapter, m);
    }

    /// Control: with question 2 resolved, orders on exactly the unresolved questions 0 and 1 settle
    function test_exactUnresolvedSet_settles() public {
        (bytes32[3] memory q, uint256[3] memory yes) = _marketWithQ2ResolvedNo();
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, 0.40e6, 1e6, q[0], 0, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](1);
        m.makers[0].orders[0] = _createAndSignOrder(user2, yes[1], 0, 0.60e6, 1e6, q[1], 0, _user2PK);
        m.makers[0].makerFillAmounts = _single(0.60e6);
        m.makers[0].makerFeeAmounts = _single(0);
        m.takerFillAmounts = _single(0.40e6);
        m.takerFeeAmounts = _single(0);

        _hybrid(adapter, m);
        assertEq(ctf.balanceOf(user1, yes[0]), 1e6, "taker YES0");
        assertEq(ctf.balanceOf(user2, yes[1]), 1e6, "maker YES1");
        assertEq(ctf.balanceOf(address(adapter), yes[0]), 0, "no YES0 left");
        assertEq(ctf.balanceOf(address(adapter), yes[1]), 0, "no YES1 left");
    }

    /// Any market size (2-12 questions), any questions resolved (at least two left open), the taker on any open
    /// question: orders on exactly the open questions settle. Dropping one, swapping one onto a resolved question,
    /// adding one on a resolved question, or repeating one reverts before anything moves.
    function testFuzz_anyMarketSize_exactSetOnly(uint8 n, uint256 resolvedSeed, uint256 takerSeed, uint8 breakKind)
        public
    {
        n = uint8(bound(n, 2, 12));
        (bytes32[] memory q, uint256 resolved) = _marketWithResolved(n, resolvedSeed);
        uint256[] memory open = _indexes(((1 << n) - 1) & ~resolved, n);
        uint256 taker = open[bound(takerSeed, 0, open.length - 1)];
        uint256 cents = (100 + open.length - 1) / open.length; // prices sum to at least 1.00

        uint256[] memory makers = _without(open, taker);

        // A broken variant reverts before anything moves
        CrossMatch memory bad = _crossOver(q, taker, _broken(makers, taker, resolved, breakKind % 4), cents);
        vm.expectRevert(ICrossMatchingAdapter.MissingUnresolvedQuestion.selector);
        _hybrid(adapter, bad);

        // The exact set settles: every buyer gets its YES and the adapter keeps none of the open questions' YES
        CrossMatch memory good = _crossOver(q, taker, makers, cents);
        _hybrid(adapter, good);
        assertEq(ctf.balanceOf(user1, good.taker.tokenId), 1e6, "taker YES");
        for (uint256 i = 0; i < makers.length; i++) {
            OrderIntent memory o = good.makers[0].orders[i];
            assertEq(ctf.balanceOf(o.order.maker, o.tokenId), 1e6, "maker YES");
        }
        for (uint256 i = 0; i < open.length; i++) {
            assertEq(ctf.balanceOf(address(adapter), negRiskAdapter.getPositionId(q[open[i]], true)), 0, "YES left");
        }
    }

    /// @dev One broken copy of the makers' question list. 0: drop one; 1: swap one onto a resolved question;
    /// 2: add one on a resolved question; 3: repeat the taker's question. 1 and 2 fall back to 3 with nothing resolved.
    function _broken(uint256[] memory makers, uint256 taker, uint256 resolved, uint256 kind)
        internal
        pure
        returns (uint256[] memory out)
    {
        if ((kind == 1 || kind == 2) && resolved == 0) kind = 3;
        uint256 len = kind == 0 ? makers.length - 1 : kind == 2 ? makers.length + 1 : makers.length;
        out = new uint256[](len);
        for (uint256 i = 0; i < len && i < makers.length; i++) {
            out[i] = makers[i];
        }
        if (kind == 1 || kind == 2) out[len - 1] = _indexes(resolved, 256)[0];
        else if (kind == 3) out[len - 1] = taker;
    }

    /// @dev A LONG cross-match: the taker buys YES of question `taker`, one fresh trader buys YES of each question in
    /// `makers`, all at `cents`
    function _crossOver(bytes32[] memory q, uint256 taker, uint256[] memory makers, uint256 cents)
        internal
        returns (CrossMatch memory m)
    {
        uint256 price = cents * 1e4;
        m.taker = _createAndSignOrder(user1, negRiskAdapter.getPositionId(q[taker], true), 0, price, 1e6, q[taker], 0, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](makers.length);
        m.makers[0].makerFillAmounts = new uint256[](makers.length);
        m.makers[0].makerFeeAmounts = new uint256[](makers.length);
        for (uint256 i = 0; i < makers.length; i++) {
            (address trader, uint256 pk) = _fundedUser(string(abi.encodePacked("trader", vm.toString(i))));
            bytes32 qi = q[makers[i]];
            m.makers[0].orders[i] = _createAndSignOrder(trader, negRiskAdapter.getPositionId(qi, true), 0, price, 1e6, qi, 0, pk);
            m.makers[0].makerFillAmounts[i] = price;
        }
        m.takerFillAmounts = _single(price);
        m.takerFeeAmounts = _single(0);
    }

    /// @dev The set bits of `mask` below `n`, in order
    function _indexes(uint256 mask, uint256 n) internal pure returns (uint256[] memory out) {
        out = new uint256[](_popcount(mask));
        uint256 j;
        for (uint256 i = 0; i < n && j < out.length; i++) {
            if (mask & (1 << i) != 0) out[j++] = i;
        }
    }

    function _without(uint256[] memory list, uint256 x) internal pure returns (uint256[] memory out) {
        out = new uint256[](list.length - 1);
        uint256 j;
        for (uint256 i = 0; i < list.length; i++) {
            if (list[i] != x) out[j++] = list[i];
        }
    }

    function _popcount(uint256 x) internal pure returns (uint256 c) {
        for (; x != 0; x &= x - 1) {
            c++;
        }
    }

    /// @dev Market of `n` questions with a random set resolved NO, keeping at least two unresolved
    function _marketWithResolved(uint8 n, uint256 seed) internal returns (bytes32[] memory q, uint256 resolved) {
        q = new bytes32[](n);
        q[0] = questionId;
        for (uint256 i = 1; i < n; i++) {
            q[i] = negRiskOperator.prepareQuestion(marketId, bytes(abi.encodePacked("Q", i)), bytes32(i + 1));
            ctfExchange.registerToken(
                negRiskAdapter.getPositionId(q[i], true),
                negRiskAdapter.getPositionId(q[i], false),
                negRiskAdapter.getConditionId(q[i]),
                q[i]
            );
        }
        negRiskAdapter.setPrepared(marketId);

        uint256 all = (1 << n) - 1;
        resolved = bound(seed, 0, all);
        while (_popcount(all & ~resolved) < 2) {
            resolved &= resolved - 1; // un-resolve the lowest resolved question
        }
        uint256[] memory payouts = new uint256[](2);
        payouts[1] = 1_000_000; // NO
        for (uint256 i = 0; i < n; i++) {
            if (resolved & (1 << i) == 0) continue;
            vm.prank(oracle);
            negRiskOperator.reportPayouts(i == 0 ? bytes32(0) : bytes32(i + 1), payouts);
            negRiskOperator.resolveQuestion(q[i]);
        }
    }

    function _fundedUser(string memory name) internal returns (address user, uint256 pk) {
        (user, pk) = makeAddrAndKey(name);
        deal(address(usdc), user, 10e6);
        vm.startPrank(user);
        usdc.approve(address(adapter), type(uint256).max);
        ctf.setApprovalForAll(address(adapter), true);
        vm.stopPrank();
    }
}
