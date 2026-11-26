// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {ICrossMatchingAdapter} from "src/interfaces/ICrossMatchingAdapter.sol";
import {OrderIntent} from "lib/ctf-exchange/src/exchange/libraries/OrderStructs.sol";
import {ITradingEE} from "lib/ctf-exchange/src/exchange/interfaces/ITrading.sol";
import {IFeesEE} from "lib/ctf-exchange/src/exchange/interfaces/IFees.sol";
import {WrappedCollateral} from "src/WrappedCollateral.sol";

/// @notice Market BUYs through hybridMatchOrders. A market BUY is a BUY signed at the worst acceptable price with
/// makerAmount = the budget. On both paths a better price buys more shares: SINGLE groups settle on the exchange,
/// CROSS groups take the share count from the makers and charge the taker what the set actually costs.
contract CrossMatchingAdapterMarketBuyTest is CrossMatchingAdapterTestBase {
    /// @dev What one settlement did for user1
    struct Outcome {
        uint256 shares;
        uint256 debit;
        uint256 fee;
        uint256 remaining;
    }

    /// @dev One exact-cost cross match (see testFuzz_crossMarketBuy_exactCost_anyMakerMix) and what it must do
    struct ExactCost {
        bool isLong;
        uint256 fill;
        uint256 cost;
        uint256 takerQty;
        uint256 takerMaking;
        int256[3] usdc; // user1 (taker), user2, user3
        uint256[3] yes;
        uint256[3] no;
    }

    /// SINGLE group: $1 at a worst price of 0.50 against a seller at 0.40 buys 2.5 shares (not 2), like the exchange.
    function test_singleMarketBuy_betterPrice_getsAllShares() public {
        dealERC1155(address(ctf), user2, yesPositionId, 5e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yesPositionId, 0, 1e6, 2e6, questionId, 0, _user1PK); // $1, worst 0.50
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.SINGLE;
        m.makers[0].orders = new OrderIntent[](1);
        m.makers[0].orders[0] = _createAndSignOrder(user2, yesPositionId, 1, 2.5e6, 1e6, questionId, 1, _user2PK); // 0.40
        m.makers[0].makerFillAmounts = _single(2.5e6);
        m.makers[0].makerFeeAmounts = _single(0);
        m.takerFillAmounts = _single(1e6);
        m.takerFeeAmounts = _single(0);

        uint256 usdcBefore = usdc.balanceOf(user1);
        uint256 yesBefore = ctf.balanceOf(user1, yesPositionId);
        _hybrid(adapter, m);
        assertEq(usdcBefore - usdc.balanceOf(user1), 1e6, "taker: $1");
        assertEq(ctf.balanceOf(user1, yesPositionId) - yesBefore, 2.5e6, "taker: every share the $1 bought");
    }

    /// SINGLE group, over-sent: $2 sent for a $2 market BUY at worst 0.50, the seller at 0.40 only has 2.5 shares ($1).
    /// The exchange settles the taker on the $1 that executed, refunds the other $1 and leaves it on the order.
    function test_singleMarketBuy_overSend_settlesOnExecuted() public {
        dealERC1155(address(ctf), user2, yesPositionId, 5e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yesPositionId, 0, 2e6, 4e6, questionId, 0, _user1PK); // $2, worst 0.50
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.SINGLE;
        m.makers[0].orders = new OrderIntent[](1);
        m.makers[0].orders[0] = _createAndSignOrder(user2, yesPositionId, 1, 2.5e6, 1e6, questionId, 1, _user2PK); // 0.40
        m.makers[0].makerFillAmounts = _single(2.5e6);
        m.makers[0].makerFeeAmounts = _single(0);
        m.takerFillAmounts = _single(2e6); // the whole budget
        m.takerFeeAmounts = _single(0);

        uint256 usdcBefore = usdc.balanceOf(user1);
        uint256 yesBefore = ctf.balanceOf(user1, yesPositionId);
        _hybrid(adapter, m);
        assertEq(usdcBefore - usdc.balanceOf(user1), 1e6, "taker: pays the $1 that executed");
        assertEq(ctf.balanceOf(user1, yesPositionId) - yesBefore, 2.5e6, "taker: every share");
        assertEq(
            ctfExchange.getOrderStatus(ctfExchange.hashOrder(m.taker.order)).remaining, 2e6, "$1 of budget left (2 shares at 0.50)"
        );
    }

    /// LONG cross: a market BUY of YES0 with $0.50 at a worst price of 0.50, against makers buying YES1 and YES2 at
    /// 0.30 each. The set costs the taker 0.40 a share, so the $0.50 buys 1.25 shares and is all spent.
    function test_crossMarketBuy_long_betterPrice_getsMoreShares() public {
        (CrossMatch memory m, uint256 yes0) = _longBetterPrice(0.50e6);
        uint256 usdcBefore = usdc.balanceOf(user1);
        _hybrid(adapter, m);
        assertEq(ctf.balanceOf(user1, yes0), 1.25e6, "taker: 1.25 shares, not 1");
        assertEq(usdcBefore - usdc.balanceOf(user1), 0.50e6, "taker: the whole $0.50, nothing back");
        assertTrue(ctfExchange.getOrderStatus(ctfExchange.hashOrder(m.taker.order)).isFilledOrCancelled, "budget used");
    }

    /// SHORT cross: a market BUY of NO0 with $0.60 at a worst NO price of 0.60, against makers selling YES1 and YES2
    /// at 0.25 each. The set costs the taker 0.50 a share, so the $0.60 buys 1.2 shares.
    function test_crossMarketBuy_short_betterPrice_getsMoreShares() public {
        (bytes32[3] memory q, uint256[3] memory yes, uint256[3] memory no) = _threeQuestions();
        dealERC1155(address(ctf), user2, yes[1], 5e6);
        dealERC1155(address(ctf), user3, yes[2], 5e6);
        _backCtf(10e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, no[0], 0, 0.60e6, 1e6, q[0], 1, _user1PK); // $0.60, worst NO 0.60
        m.makers = _crossGroup(
            _createAndSignOrder(user2, yes[1], 1, 2e6, 0.5e6, q[1], 1, _user2PK), // sells YES1 at 0.25
            _createAndSignOrder(user3, yes[2], 1, 2e6, 0.5e6, q[2], 1, _user3PK), // sells YES2 at 0.25
            1.2e6,
            1.2e6
        );
        m.takerFillAmounts = _single(0.60e6);
        m.takerFeeAmounts = _single(0);

        uint256 usdcBefore = usdc.balanceOf(user1);
        _hybrid(adapter, m);
        assertEq(ctf.balanceOf(user1, no[0]), 1.2e6, "taker: 1.2 shares, not 1");
        assertEq(usdcBefore - usdc.balanceOf(user1), 0.60e6, "taker: the whole $0.60");
    }

    /// Cost sent exactly leaves nothing to refund: the adapter doesn't make a zero unwrap to the taker
    function test_crossMarketBuy_exactCost_noZeroRefund() public {
        (CrossMatch memory m,) = _longBetterPrice(0.50e6);
        vm.expectCall(address(wcol), abi.encodeCall(WrappedCollateral.unwrap, (user1, 0)), 0);
        _hybrid(adapter, m);
    }

    /// The set costs more than the operator sent ($0.50 against $0.40): the match reverts
    function test_crossMarketBuy_costAboveSent_reverts() public {
        (CrossMatch memory m,) = _longBetterPrice(0.40e6);
        vm.expectRevert(ITradingEE.AssetAccountingMismatch.selector);
        _hybrid(adapter, m);
    }

    /// A cost that works out above the taker's worst price reverts: 3 shares for 3 units of cash is 1.00 a share,
    /// above the 0.40 signed (3 units at 0.40 must buy at least 7 shares)
    function test_crossMarketBuy_roundingAboveLimit_reverts() public {
        (bytes32[3] memory q, uint256[3] memory yes,) = _threeQuestions();
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, 0.40e6, 1e6, q[0], 0, _user1PK);
        m.makers = _crossGroup(
            _createAndSignOrder(user2, yes[1], 0, 0.30e6, 1e6, q[1], 0, _user2PK), // 1 unit buys 3 shares, pays 0
            _createAndSignOrder(user3, yes[2], 0, 0.30e6, 1e6, q[2], 0, _user3PK),
            1,
            1
        );
        m.takerFillAmounts = _single(3);
        m.takerFeeAmounts = _single(0);

        vm.expectRevert(ITradingEE.TooLittleTokensReceived.selector);
        _hybrid(adapter, m);
    }

    /// LONG, cost sent exactly, a selling maker and a fill that isn't round: the seller's flash-mint covers what the
    /// rounded cash amounts leave short, so the split is funded exactly and nothing is left in the adapter
    function test_crossMarketBuy_long_exactCost_sellingMaker_nonRoundFill_settles() public {
        (bytes32[3] memory q, uint256[3] memory yes, uint256[3] memory no) = _threeQuestions();
        dealERC1155(address(ctf), user3, no[2], 5e6);
        _backCtf(10e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, 1e6, 2e6, q[0], 0, _user1PK); // YES0 at 0.50
        m.makers = _crossGroup(
            _createAndSignOrder(user2, yes[1], 0, 0.6e6, 2e6, q[1], 0, _user2PK), // buys YES1 at 0.30
            _createAndSignOrder(user3, no[2], 1, 2e6, 1.4e6, q[2], 0, _user3PK), // sells NO2 at YES 0.30
            300_001, // -> 1_000_003 shares, pays 300_000
            1_000_003 // receives 700_002
        );
        // makers cover 300_000 + (1_000_003 - 700_002) = 600_001 of the 1_000_003 set: the taker pays 400_002
        m.takerFillAmounts = _single(400_002);
        m.takerFeeAmounts = _single(0);

        uint256 usdcBefore = usdc.balanceOf(user1);
        _hybrid(adapter, m);
        assertEq(ctf.balanceOf(user1, yes[0]), 1_000_003, "taker: every share");
        assertEq(usdcBefore - usdc.balanceOf(user1), 400_002, "taker: the exact cost");
        _assertAdapterEmpty(yes, no);
    }

    /// SHORT, cost sent exactly, a buying maker before a selling one and a fill that isn't round. With the seller's
    /// flash-mint at its counterPayAmount this was short at the seller's split; fill - payAmount funds it exactly.
    function test_crossMarketBuy_short_exactCost_buyerThenSeller_nonRoundFill_settles() public {
        (bytes32[3] memory q, uint256[3] memory yes, uint256[3] memory no) = _threeQuestions();
        dealERC1155(address(ctf), user3, yes[2], 5e6);
        _backCtf(10e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, no[0], 0, 1.9e6, 2e6, q[0], 1, _user1PK); // NO0 at YES 0.05
        m.makers = _crossGroup(
            _createAndSignOrder(user2, no[1], 0, 0.6e6, 2e6, q[1], 1, _user2PK), // buys NO1 at YES 0.70
            _createAndSignOrder(user3, yes[2], 1, 2e6, 0.5e6, q[2], 1, _user3PK), // sells YES2 at 0.25
            300_001, // -> 1_000_003 shares, pays 300_000
            1_000_003 // receives 250_000
        );
        // makers cover (1_000_003 - 300_000) + 250_000 = 950_003: the taker pays that
        m.takerFillAmounts = _single(950_003);
        m.takerFeeAmounts = _single(0);

        uint256 usdcBefore = usdc.balanceOf(user1);
        _hybrid(adapter, m);
        assertEq(ctf.balanceOf(user1, no[0]), 1_000_003, "taker: every share");
        assertEq(usdcBefore - usdc.balanceOf(user1), 950_003, "taker: the exact cost");
        _assertAdapterEmpty(yes, no);
    }

    /// $1 sent for a $1 order, but the makers only take 1 share at a cost of 0.40: the order records the $0.40 it
    /// paid, so $0.60 of budget stays on it
    function test_crossMarketBuy_unusedBudgetStays() public {
        (bytes32[3] memory q, uint256[3] memory yes,) = _threeQuestions();
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, 1e6, 2e6, q[0], 0, _user1PK); // $1, worst 0.50
        m.makers = _crossGroup(
            _createAndSignOrder(user2, yes[1], 0, 0.30e6, 1e6, q[1], 0, _user2PK), // buys YES1 at 0.30
            _createAndSignOrder(user3, yes[2], 0, 0.30e6, 1e6, q[2], 0, _user3PK), // buys YES2 at 0.30
            0.30e6,
            0.30e6
        );
        m.takerFillAmounts = _single(1e6);
        m.takerFeeAmounts = _single(0);

        uint256 usdcBefore = usdc.balanceOf(user1);
        _hybrid(adapter, m);
        assertEq(usdcBefore - usdc.balanceOf(user1), 0.40e6, "taker: pays the cost");
        assertEq(ctfExchange.getOrderStatus(ctfExchange.hashOrder(m.taker.order)).remaining, 1.2e6, "$0.60 left");
    }

    /// One $2 budget at worst 0.50 split across a SINGLE group (over-sent) and a CROSS group in one call. The cross
    /// group costs $1 for 2.5 shares; the SINGLE group is sent $1.50 and executes $1 for 2.5 shares: 5 shares for $2,
    /// and the budget is exactly used.
    function test_hybrid_singleAndCross_shareOneBudget() public {
        (bytes32[3] memory q, uint256[3] memory yes,) = _threeQuestions();
        dealERC1155(address(ctf), user2, yes[0], 5e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, 2e6, 4e6, q[0], 0, _user1PK); // $2, worst 0.50
        m.makers = new ICrossMatchingAdapter.MakerOrder[](2);
        m.makers[0] = _singleGroup(_createAndSignOrder(user2, yes[0], 1, 2.5e6, 1e6, q[0], 1, _user2PK), 2.5e6); // 0.40
        m.makers[1] = _crossGroup(
            _createAndSignOrder(user2, yes[1], 0, 0.9e6, 3e6, q[1], 0, _user2PK), // buys YES1 at 0.30
            _createAndSignOrder(user3, yes[2], 0, 0.9e6, 3e6, q[2], 0, _user3PK), // buys YES2 at 0.30
            0.75e6,
            0.75e6
        )[0];
        m.takerFillAmounts = _pair(1.5e6, 1e6); // SINGLE over-sent, CROSS its cost
        m.takerFeeAmounts = _pair(0, 0);

        Outcome memory o = _settle(m, yes[0]);
        assertEq(o.shares, 5e6, "taker: 2.5 + 2.5 shares");
        assertEq(o.debit, 2e6, "taker: the whole $2");
        assertTrue(ctfExchange.getOrderStatus(ctfExchange.hashOrder(m.taker.order)).isFilledOrCancelled, "budget used");
    }

    /// Spec Y9: the same executed cash at the same effective price (0.40) gives the same shares, fee and net debit on
    /// the exchange path and the cross path, and the same remaining budget. What each pulls in the meantime differs:
    /// the exchange pulls what was sent + fee and refunds, the adapter pulls exactly the cost + fee.
    function test_paired_exchangeAndCross_sameSharesFeeNetDebit() public {
        (bytes32[3] memory q, uint256[3] memory yes,) = _threeQuestions();
        dealERC1155(address(ctf), user2, yes[0], 5e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, 2e6, 4e6, q[0], 0, _user1PK); // $2, worst 0.50
        m.takerFillAmounts = _single(1.5e6); // over-sent on both paths: $1 executes
        m.takerFeeAmounts = _single(50_000); // 5% of the $1 executed

        // Exchange path: a seller at 0.40
        uint256 snapshot = vm.snapshot();
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0] = _singleGroup(_createAndSignOrder(user2, yes[0], 1, 2.5e6, 1e6, q[0], 1, _user2PK), 2.5e6);
        vm.prank(user1);
        usdc.approve(address(ctfExchange), 1_550_000); // exactly what was sent + fee
        Outcome memory viaExchange = _settle(m, yes[0]);
        vm.revertTo(snapshot);

        // Cross path: buyers of YES1 and YES2 at 0.30
        m.makers = _crossGroup(
            _createAndSignOrder(user2, yes[1], 0, 0.9e6, 3e6, q[1], 0, _user2PK),
            _createAndSignOrder(user3, yes[2], 0, 0.9e6, 3e6, q[2], 0, _user3PK),
            0.75e6,
            0.75e6
        );
        vm.prank(user1);
        usdc.approve(address(adapter), 1_050_000); // exactly the cost + fee
        Outcome memory viaCross = _settle(m, yes[0]);

        Outcome[2] memory both = [viaExchange, viaCross];
        for (uint256 i = 0; i < 2; i++) {
            assertEq(both[i].shares, 2.5e6, "shares");
            assertEq(both[i].debit, 1_050_000, "net debit: $1 + fee");
            assertEq(both[i].fee, 50_000, "fee");
            assertEq(both[i].remaining, 2e6, "$1 of budget left");
        }
    }

    /// Spec Y12: the same $1.50 at the same effective price (0.50), filled once on the exchange or as three cross
    /// matches. Shares and cash are equal; the remaining budget differs only by rounding dust (under one unit per
    /// fill), and neither path can ever spend more than the $6 signed.
    function test_paired_sameCashDifferentFillCounts_remainingWithinDust() public {
        (bytes32[3] memory q, uint256[3] memory yes,) = _threeQuestions();
        dealERC1155(address(ctf), user2, yes[0], 5e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, 6e6, 10e6, q[0], 0, _user1PK); // $6, worst 0.60
        m.takerFeeAmounts = _single(0);

        // Exchange path: one fill, 3 YES at 0.50
        uint256 snapshot = vm.snapshot();
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0] = _singleGroup(_createAndSignOrder(user2, yes[0], 1, 3e6, 1.5e6, q[0], 1, _user2PK), 3e6);
        m.takerFillAmounts = _single(1.5e6);
        Outcome memory once = _settle(m, yes[0]);
        vm.revertTo(snapshot);

        // Cross path: three matches of 1 share each, makers at 0.30 and 0.20 (cost 0.50, uses ceil(0.5 / 0.6) each)
        m.makers = _crossGroup(
            _createAndSignOrder(user2, yes[1], 0, 0.9e6, 3e6, q[1], 0, _user2PK),
            _createAndSignOrder(user3, yes[2], 0, 0.6e6, 3e6, q[2], 0, _user3PK),
            0.3e6,
            0.2e6
        );
        m.takerFillAmounts = _single(0.5e6);
        Outcome memory thrice;
        for (uint256 i = 0; i < 3; i++) {
            Outcome memory o = _settle(m, yes[0]);
            thrice.shares += o.shares;
            thrice.debit += o.debit;
            thrice.remaining = o.remaining;
        }

        assertEq(once.shares, 3e6, "exchange: shares");
        assertEq(thrice.shares, 3e6, "cross: shares");
        assertEq(once.debit, 1.5e6, "exchange: cash");
        assertEq(thrice.debit, 1.5e6, "cross: cash");
        assertEq(once.remaining, 7_500_000, "exchange: remaining");
        assertEq(thrice.remaining, 7_499_998, "cross: remaining, 833_334 used per match");
        assertLe(once.remaining - thrice.remaining, 3, "differs by under one unit per fill");
        assertLe(once.debit + once.remaining * 6e6 / 10e6, 6e6, "exchange: never more than signed");
        assertLe(thrice.debit + thrice.remaining * 6e6 / 10e6, 6e6, "cross: never more than signed");
    }

    /// Spec Z1 on a cross group: "$1 including fees" is signed as a budget of 1 / 1.05 = $0.952380, and the 5% cap on
    /// the cost keeps cost + fee within $1
    function test_crossMarketBuy_feeInclusiveBudget_neverExceedsX() public {
        uint256 x = 1e6;
        uint256 budget = x * 10_000 / 10_500; // 952_380
        (bytes32[3] memory q, uint256[3] memory yes,) = _threeQuestions();
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, budget, budget * 2, q[0], 0, _user1PK); // worst 0.50
        m.makers = _crossGroup(
            _createAndSignOrder(user2, yes[1], 0, 0.9e6, 3e6, q[1], 0, _user2PK), // buys YES1 at 0.30
            _createAndSignOrder(user3, yes[2], 0, 0.9e6, 3e6, q[2], 0, _user3PK), // buys YES2 at 0.30
            714_285, // 2_380_950 shares each
            714_285
        );
        m.takerFillAmounts = _single(budget); // the set costs exactly the budget
        uint256 fee = budget * 500 / 10_000; // 47_619, the most the cap allows

        m.takerFeeAmounts = _single(fee + 1);
        vm.expectRevert(IFeesEE.FeeExceedsMaxRate.selector);
        _hybrid(adapter, m);

        m.takerFeeAmounts = _single(fee);
        uint256 usdcBefore = usdc.balanceOf(user1);
        _hybrid(adapter, m);
        assertEq(usdcBefore - usdc.balanceOf(user1), budget + fee, "taker: cost + fee");
        assertLe(usdcBefore - usdc.balanceOf(user1), x, "never more than X");
    }

    /// A BUY taker's share count comes from the makers, so a CROSS group with no makers reverts (reachable only in a
    /// market with one unresolved question)
    function test_crossMarketBuy_noMakers_reverts() public {
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yesPositionId, 0, 0.50e6, 1e6, questionId, 0, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](0);
        m.makers[0].makerFillAmounts = new uint256[](0);
        m.makers[0].makerFeeAmounts = new uint256[](0);
        m.takerFillAmounts = _single(0.50e6);
        m.takerFeeAmounts = _single(0);

        vm.expectRevert(ICrossMatchingAdapter.InvalidFillAmount.selector);
        _hybrid(adapter, m);
    }

    /// D1 at its boundary: a buyer of YES1 at 0.60 and a seller of NO2 at YES 0.40 put in exactly the whole set. The
    /// taker (YES0 at 0.50, quantity 2) is charged its signed price for the share and gets it all back: net 0, and
    /// its order records the $0.50
    function test_crossTakerBuy_d1_makersCoverExactlyTheSet() public {
        (CrossMatch memory m, uint256[3] memory yes, uint256[3] memory no) = _d1Cross(0.6e6);
        uint256[3] memory before = [usdc.balanceOf(user1), usdc.balanceOf(user2), usdc.balanceOf(user3)];
        _hybrid(adapter, m);

        assertEq(usdc.balanceOf(user1), before[0], "taker: pays $0.50, gets $0.50 back");
        assertEq(ctf.balanceOf(user1, yes[0]), 1e6, "taker: the share");
        assertEq(before[1] - usdc.balanceOf(user2), 0.6e6, "buyer pays 0.60");
        assertEq(usdc.balanceOf(user3) - before[2], 0.6e6, "NO seller gets 0.60");
        assertEq(ctfExchange.getOrderStatus(ctfExchange.hashOrder(m.taker.order)).remaining, 1e6, "records $0.50");
        _assertAdapterEmpty(yes, no);
    }

    /// One tick below D1 (the buyer at 0.599): the makers put in 0.999 of the set, so the taker pays the 0.001 left for
    /// the share and its order records that $0.001
    function test_crossTakerBuy_oneTickBelowD1_paysTheCost() public {
        (CrossMatch memory m, uint256[3] memory yes, uint256[3] memory no) = _d1Cross(0.599e6);
        uint256 usdcBefore = usdc.balanceOf(user1);
        _hybrid(adapter, m);

        assertEq(usdcBefore - usdc.balanceOf(user1), 1_000, "taker: pays the cost");
        assertEq(ctf.balanceOf(user1, yes[0]), 1e6, "taker: the share");
        assertEq(
            ctfExchange.getOrderStatus(ctfExchange.hashOrder(m.taker.order)).remaining, 2e6 - 2_000, "records $0.001"
        );
        _assertAdapterEmpty(yes, no);
    }

    /// D1 with a selling maker and a fill that isn't round: makers put in 700_002 + (1_000_003 - 550_001) = 1_150_004,
    /// more than the 1_000_003 set, so the taker pays its signed 500_001 and gets 650_002 back (+150_001 net)
    function test_crossTakerBuy_d1_sellingMaker_nonRoundFill_refundsSurplus() public {
        (bytes32[3] memory q, uint256[3] memory yes, uint256[3] memory no) = _threeQuestions();
        _backCtf(10e6);
        uint256 fill = 1_000_003;
        CrossMatch memory m;
        uint256 takerMaking;
        (m.taker, takerMaking) = _participant(Leg(0, q[0], true, true, 0.50e6, fill)); // buys YES0 at 0.50
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](2);
        m.makers[0].makerFillAmounts = new uint256[](2);
        m.makers[0].makerFeeAmounts = new uint256[](2);
        (m.makers[0].orders[0], m.makers[0].makerFillAmounts[0]) = _participant(Leg(1, q[1], true, true, 0.70e6, fill));
        (m.makers[0].orders[1], m.makers[0].makerFillAmounts[1]) = _participant(Leg(2, q[2], true, false, 0.45e6, fill));
        m.takerFillAmounts = _single(takerMaking);
        m.takerFeeAmounts = _single(0);

        uint256[3] memory before = [usdc.balanceOf(user1), usdc.balanceOf(user2), usdc.balanceOf(user3)];
        _hybrid(adapter, m);
        assertEq(usdc.balanceOf(user1) - before[0], 150_001, "taker: the makers' surplus");
        assertEq(ctf.balanceOf(user1, yes[0]), fill, "taker: every share");
        assertEq(before[1] - usdc.balanceOf(user2), 700_002, "buyer pays its price");
        assertEq(usdc.balanceOf(user3) - before[2], 550_001, "NO seller gets its price");
        _assertAdapterEmpty(yes, no);
    }

    /// Cost sent exactly, any maker mix, LONG and SHORT, 0.1c prices and fills that aren't round. The taker pays the
    /// cost and gets every share, each maker pays or gets its own price's cash, the order records the cost rounded
    /// up, and nothing is left in the adapter. One unit less than the cost reverts, and so does a cost that works
    /// out above the taker's worst price (prices summing to exactly 1.00 with rounding).
    function testFuzz_crossMarketBuy_exactCost_anyMakerMix(uint8 shape, uint256 fill, uint256 c0, uint256 c1, uint256 c2)
        public
    {
        (CrossMatch memory m, ExactCost memory e) = _exactCostCross(shape, fill, c0, c1, c2);

        m.takerFillAmounts = _single(e.cost - 1);
        vm.expectRevert(ITradingEE.AssetAccountingMismatch.selector);
        _hybrid(adapter, m);

        m.takerFillAmounts = _single(e.cost);
        if (e.cost * e.takerQty / e.takerMaking > e.fill) {
            vm.expectRevert(ITradingEE.TooLittleTokensReceived.selector);
            _hybrid(adapter, m);
            return;
        }

        address[3] memory users = [user1, user2, user3];
        uint256[3] memory before = [usdc.balanceOf(user1), usdc.balanceOf(user2), usdc.balanceOf(user3)];
        _hybrid(adapter, m);
        for (uint256 i = 0; i < 3; i++) {
            assertEq(int256(usdc.balanceOf(users[i])) - int256(before[i]), e.usdc[i], "USDC");
        }
        assertEq(ctf.balanceOf(user1, m.taker.tokenId), e.fill, "taker: every share");
        assertEq(
            ctfExchange.getOrderStatus(ctfExchange.hashOrder(m.taker.order)).remaining,
            e.takerQty - (e.cost * e.takerQty + e.takerMaking - 1) / e.takerMaking,
            "taker: records the cost, rounded up"
        );
        _assertAdapterEmpty(e.yes, e.no);
    }

    /// @dev LONG D1 shape: user1 buys YES0 at 0.50 (quantity 2, sends $0.50); user2 buys YES1 at `buyerPrice` for 1
    /// share; user3 sells 1 NO2 at YES 0.40
    function _d1Cross(uint256 buyerPrice)
        internal
        returns (CrossMatch memory m, uint256[3] memory yes, uint256[3] memory no)
    {
        bytes32[3] memory q;
        (q, yes, no) = _threeQuestions();
        dealERC1155(address(ctf), user3, no[2], 5e6);
        _backCtf(10e6);
        m.taker = _createAndSignOrder(user1, yes[0], 0, 1e6, 2e6, q[0], 0, _user1PK);
        m.makers = _crossGroup(
            _createAndSignOrder(user2, yes[1], 0, buyerPrice, 1e6, q[1], 0, _user2PK),
            _createAndSignOrder(user3, no[2], 1, 1e6, 0.6e6, q[2], 0, _user3PK),
            buyerPrice,
            1e6
        );
        m.takerFillAmounts = _single(0.5e6);
        m.takerFeeAmounts = _single(0);
    }

    /// @dev A random exact-cost cross match: the taker BUYs 10 shares (YES0 LONG, NO0 SHORT) at its worst price;
    /// shape bit 0 = SHORT, bits 1-2 = maker 1/2 sells. LONG makers cover under 0.998 of the set (never D1).
    function _exactCostCross(uint8 shape, uint256 fill, uint256 c0, uint256 c1, uint256 c2)
        internal
        returns (CrossMatch memory m, ExactCost memory e)
    {
        bytes32[3] memory q;
        (q, e.yes, e.no) = _threeQuestions();
        _backCtf(10e6);
        e.isLong = shape & 1 == 0;
        e.fill = bound(fill, 1_000, 1e6);
        uint256[3] memory prices = _exactCostPrices(e.isLong, c0, c1, c2);

        e.takerQty = 10e6;
        e.takerMaking = (e.isLong ? prices[0] : 1e6 - prices[0]) * e.takerQty / 1e6;
        m.taker = _createAndSignOrder(
            user1, e.isLong ? e.yes[0] : e.no[0], 0, e.takerMaking, e.takerQty, q[0], e.isLong ? 0 : 1, _user1PK
        );

        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](2);
        m.makers[0].makerFillAmounts = new uint256[](2);
        m.makers[0].makerFeeAmounts = new uint256[](2);
        uint256 makersIn;
        for (uint256 i = 1; i < 3; i++) {
            bool buys = shape & (1 << i) == 0;
            (m.makers[0].orders[i - 1], m.makers[0].makerFillAmounts[i - 1]) =
                _participant(Leg(i, q[i], e.isLong, buys, prices[i], e.fill));
            bool isYes = e.isLong == buys;
            uint256 cash = (isYes ? prices[i] : 1e6 - prices[i]) * e.fill / 1e6;
            e.usdc[i] = buys ? -int256(cash) : int256(cash);
            makersIn += isYes ? cash : e.fill - cash;
        }
        e.cost = e.isLong ? e.fill - makersIn : makersIn;
        e.usdc[0] = -int256(e.cost);
        m.takerFeeAmounts = _single(0);
    }

    /// @dev YES prices on the 0.1c tick. LONG: sum at least 1.00 with the makers under 0.998; SHORT: sum at most 1.00.
    function _exactCostPrices(bool isLong, uint256 c0, uint256 c1, uint256 c2)
        internal
        view
        returns (uint256[3] memory prices)
    {
        if (isLong) {
            c1 = bound(c1, 1, 996);
            c2 = bound(c2, 1, 997 - c1);
            c0 = bound(c0, 1000 - c1 - c2, 999);
        } else {
            c1 = bound(c1, 1, 997);
            c2 = bound(c2, 1, 998 - c1);
            c0 = bound(c0, 1, 1000 - c1 - c2);
        }
        prices = [c0 * 1000, c1 * 1000, c2 * 1000];
    }

    /// @dev Settles `m` and measures user1: shares of `token` received, net USDC paid, fee received by the fee receiver,
    /// and the taker order's remaining budget
    function _settle(CrossMatch memory m, uint256 token) internal returns (Outcome memory o) {
        uint256 usdcBefore = usdc.balanceOf(user1);
        uint256 sharesBefore = ctf.balanceOf(user1, token);
        uint256 receiverBefore = usdc.balanceOf(feeReceiver);
        _hybrid(adapter, m);
        o.shares = ctf.balanceOf(user1, token) - sharesBefore;
        o.debit = usdcBefore - usdc.balanceOf(user1);
        o.fee = usdc.balanceOf(feeReceiver) - receiverBefore;
        o.remaining = ctfExchange.getOrderStatus(ctfExchange.hashOrder(m.taker.order)).remaining;
    }

    /// @dev One SINGLE group of one maker, settled by the exchange
    function _singleGroup(OrderIntent memory maker, uint256 fill)
        internal
        pure
        returns (ICrossMatchingAdapter.MakerOrder memory group)
    {
        group.orderType = ICrossMatchingAdapter.OrderType.SINGLE;
        group.orders = new OrderIntent[](1);
        group.orders[0] = maker;
        group.makerFillAmounts = _single(fill);
        group.makerFeeAmounts = _single(0);
    }

    /// @dev LONG: user1 BUYs YES0 for $0.50 at worst 0.50 (quantity 1); user2/user3 buy YES1/YES2 at 0.30 with
    /// 0.375 cash each (1.25 shares). The operator sends `takerFill`.
    function _longBetterPrice(uint256 takerFill) internal returns (CrossMatch memory m, uint256 yes0) {
        (bytes32[3] memory q, uint256[3] memory yes,) = _threeQuestions();
        m.taker = _createAndSignOrder(user1, yes[0], 0, 0.50e6, 1e6, q[0], 0, _user1PK);
        m.makers = _crossGroup(
            _createAndSignOrder(user2, yes[1], 0, 0.60e6, 2e6, q[1], 0, _user2PK),
            _createAndSignOrder(user3, yes[2], 0, 0.60e6, 2e6, q[2], 0, _user3PK),
            0.375e6,
            0.375e6
        );
        m.takerFillAmounts = _single(takerFill);
        m.takerFeeAmounts = _single(0);
        yes0 = yes[0];
    }

    /// @dev One CROSS group of two makers with their fills and zero fees
    function _crossGroup(OrderIntent memory a, OrderIntent memory b, uint256 fillA, uint256 fillB)
        internal
        pure
        returns (ICrossMatchingAdapter.MakerOrder[] memory makers)
    {
        makers = new ICrossMatchingAdapter.MakerOrder[](1);
        makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        makers[0].orders = new OrderIntent[](2);
        makers[0].orders[0] = a;
        makers[0].orders[1] = b;
        makers[0].makerFillAmounts = _pair(fillA, fillB);
        makers[0].makerFeeAmounts = _pair(0, 0);
    }

    /// @dev Nothing is left in the adapter: no USDC, no WCOL, no position of the three questions
    function _assertAdapterEmpty(uint256[3] memory yes, uint256[3] memory no) internal {
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter USDC");
        assertEq(wcol.balanceOf(address(adapter)), 0, "adapter WCOL");
        for (uint256 i = 0; i < 3; i++) {
            assertEq(ctf.balanceOf(address(adapter), yes[i]), 0, "adapter YES");
            assertEq(ctf.balanceOf(address(adapter), no[i]), 0, "adapter NO");
        }
    }
}
