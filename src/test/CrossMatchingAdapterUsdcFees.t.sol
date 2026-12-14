// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {ICrossMatchingAdapter} from "src/interfaces/ICrossMatchingAdapter.sol";
import {OrderIntent} from "lib/ctf-exchange/src/exchange/libraries/OrderStructs.sol";
import {IFeesEE} from "lib/ctf-exchange/src/exchange/interfaces/IFees.sol";
import {ITradingEE} from "lib/ctf-exchange/src/exchange/interfaces/ITrading.sol";

/// @notice Operator-supplied USDC fees on hybridMatchOrders. Every fee is paid in USDC to the fee receiver:
/// a BUY fee on top of the cash (pulled with it, never wrapped), a SELL fee out of the proceeds. Makers are
/// capped by the exchange on their own amounts; the taker on what it actually spends (BUY) or receives (SELL).
/// One share = 1e6; every fee is at the 5% cap unless stated.
contract CrossMatchingAdapterUsdcFeesTest is CrossMatchingAdapterTestBase {
    event FeeCharged(address indexed receiver, uint256 amount);

    struct Balances {
        uint256 user1;
        uint256 user2;
        uint256 user3;
        uint256 receiver;
    }

    struct Outcome {
        Balances balances;
        uint256 wcolSupply;
        uint256[3] shares;
    }

    /*//////////////////////////////////////////////////////////////
                        CROSS-MATCH SHAPES WITH FEES
    //////////////////////////////////////////////////////////////*/

    /// LONG taker BUY at 0.50 against makers buying at 0.30 + 0.30: 0.10 surplus is refunded to the taker.
    /// The taker's fee is capped on the 0.40 it actually spends, not the 0.50 pulled.
    function test_longTakerBuy_surplus_feesInUsdc() public {
        CrossMatch memory m = _longTakerBuy(0.50e6);

        _setFees(m, 20_001, 15_000, 15_000);
        vm.expectRevert(IFeesEE.FeeExceedsMaxRate.selector);
        _hybrid(adapter, m);

        _setFees(m, 20_000, 15_001, 15_000);
        vm.expectRevert(IFeesEE.FeeExceedsMaxRate.selector);
        _hybrid(adapter, m);

        _setFees(m, 20_000, 15_000, 15_000);
        Balances memory b = _balances();
        uint256 vaultBefore = usdc.balanceOf(vault);
        _hybrid(adapter, m);
        Balances memory a = _balances();

        assertEq(b.user1 - a.user1, 0.50e6 + 20_000 - 0.10e6, "taker: pay + fee - surplus refund");
        assertEq(ctf.balanceOf(user1, m.taker.tokenId), 1e6, "taker: every share bought");
        assertEq(b.user2 - a.user2, 0.30e6 + 15_000, "maker: pay + fee");
        assertEq(ctf.balanceOf(user2, m.makers[0].orders[0].tokenId), 1e6, "maker: every share bought");
        assertEq(a.receiver - b.receiver, 50_000, "receiver");
        assertEq(usdc.balanceOf(vault), vaultBefore, "vault untouched");
        _assertNoFeeLeftovers();
    }

    /// LONG taker SELL NO for 0.60 against makers buying YES at 0.30: fees come out of the taker's proceeds.
    function test_longTakerSell_feesFromProceeds() public {
        CrossMatch memory m = _longTakerSell();

        // Taker cash is 0.60 of 1 share, so the cap is on min(0.60, 0.40) = 0.40: max taker fee 20_000, not 30_000
        _setFees(m, 20_001, 15_000, 15_000);
        vm.expectRevert(IFeesEE.FeeExceedsMaxRate.selector);
        _hybrid(adapter, m);

        _setFees(m, 20_000, 15_000, 15_000);
        Balances memory b = _balances();
        _hybrid(adapter, m);
        Balances memory a = _balances();

        assertEq(a.user1 - b.user1, 0.60e6 - 20_000, "taker: proceeds - fee");
        assertEq(b.user2 - a.user2, 0.30e6 + 15_000, "maker: pay + fee");
        assertEq(a.receiver - b.receiver, 50_000, "receiver");
        _assertNoFeeLeftovers();
    }

    /// SHORT taker BUY NO at 0.60 against makers selling YES at 0.30: sellers' fees come out of their proceeds.
    function test_shortTakerBuy_feesInUsdc() public {
        CrossMatch memory m = _shortTakerBuy();

        // Taker cash is 0.60 of 1 share, so its cap is on min(0.60, 0.40) = 0.40: max taker fee 20_000
        _setFees(m, 20_000, 15_001, 15_000);
        vm.expectRevert(IFeesEE.FeeExceedsMaxRate.selector);
        _hybrid(adapter, m);

        _setFees(m, 20_000, 15_000, 15_000);
        Balances memory b = _balances();
        _hybrid(adapter, m);
        Balances memory a = _balances();

        assertEq(b.user1 - a.user1, 0.60e6 + 20_000, "taker: pay + fee");
        assertEq(ctf.balanceOf(user1, m.taker.tokenId), 1e6, "taker: every share bought");
        assertEq(a.user2 - b.user2, 0.30e6 - 15_000, "seller: proceeds - fee");
        assertEq(a.receiver - b.receiver, 50_000, "receiver");
        _assertNoFeeLeftovers();
    }

    /// SHORT taker SELL YES for 0.30 against makers selling at 0.30 and 0.40, each with its own fee.
    function test_shortTakerSell_differentMakerFees() public {
        CrossMatch memory m = _shortTakerSell();

        _setFees(m, 15_001, 15_000, 20_000);
        vm.expectRevert(IFeesEE.FeeExceedsMaxRate.selector);
        _hybrid(adapter, m);

        _setFees(m, 15_000, 15_000, 20_000);
        Balances memory b = _balances();
        _hybrid(adapter, m);
        Balances memory a = _balances();

        assertEq(a.user1 - b.user1, 0.30e6 - 15_000, "taker: proceeds - fee");
        assertEq(a.user2 - b.user2, 0.30e6 - 15_000, "maker at 0.30");
        assertEq(a.user3 - b.user3, 0.40e6 - 20_000, "maker at 0.40");
        assertEq(a.receiver - b.receiver, 50_000, "receiver");
        _assertNoFeeLeftovers();
    }

    /// SHORT with one maker buying NO (fee on top) and one selling YES (fee from proceeds).
    function test_shortMixedMakers_feesInUsdc() public {
        (bytes32[3] memory q, uint256[3] memory yes, uint256[3] memory no) = _threeQuestions();
        dealERC1155(address(ctf), user3, yes[2], 5e6);
        _backCtf(10e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, no[0], 0, 0.50e6, 1e6, q[0], 1, _user1PK); // buys NO0 at 0.50
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](2);
        m.makers[0].orders[0] = _createAndSignOrder(user2, no[1], 0, 0.80e6, 1e6, q[1], 1, _user2PK); // buys NO1 at 0.80
        m.makers[0].orders[1] = _createAndSignOrder(user3, yes[2], 1, 1e6, 0.30e6, q[2], 1, _user3PK); // sells YES2 at 0.30
        m.makers[0].makerFillAmounts = _pair(0.80e6, 1e6);
        m.takerFillAmounts = _single(0.50e6);
        m.takerFeeAmounts = _single(0);
        m.makers[0].makerFeeAmounts = _pair(0, 0);
        // caps: taker spends (1 - 0.80) + 0.30 = 0.50 -> 25_000; buyer pays 0.80, cap on min(0.80, 0.20) = 0.20 ->
        // 10_000; seller gets 0.30, cap on min(0.30, 0.70) = 0.30 -> 15_000
        _setFees(m, 25_000, 10_000, 15_000);

        Balances memory b = _balances();
        _hybrid(adapter, m);
        Balances memory a = _balances();

        assertEq(b.user1 - a.user1, 0.50e6 + 25_000, "taker: pay + fee");
        assertEq(b.user2 - a.user2, 0.80e6 + 10_000, "NO buyer: pay + fee");
        assertEq(ctf.balanceOf(user2, no[1]), 1e6, "NO buyer: every share bought");
        assertEq(a.user3 - b.user3, 0.30e6 - 15_000, "YES seller: proceeds - fee");
        assertEq(a.receiver - b.receiver, 50_000, "receiver");
        _assertNoFeeLeftovers();
    }

    /// Each BUY fee emits FeeCharged as its cash is pulled, taker first.
    function test_crossBuyFees_emitFeeCharged() public {
        CrossMatch memory m = _longTakerBuy(0.50e6);
        _setFees(m, 20_000, 15_000, 14_000);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit FeeCharged(feeReceiver, 20_000);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit FeeCharged(feeReceiver, 15_000);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit FeeCharged(feeReceiver, 14_000);
        _hybrid(adapter, m);
    }

    /// Each SELL fee emits FeeCharged at payout: makers first, then the taker. A zero fee emits nothing.
    function test_crossSellFees_emitFeeCharged() public {
        CrossMatch memory m = _shortTakerSell();
        _setFees(m, 15_000, 0, 20_000);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit FeeCharged(feeReceiver, 20_000);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit FeeCharged(feeReceiver, 15_000);
        _hybrid(adapter, m);
    }

    /*//////////////////////////////////////////////////////////////
                        FEES ONLY EVER CHANGE USDC
    //////////////////////////////////////////////////////////////*/

    /// The same match with fee 0 and fee f, on every path: shares and WCOL supply are identical, and each
    /// party's USDC differs by exactly its own fee. Kinds 0-3: cross shapes; 4-5: SINGLE (taker BUY / SELL).
    function testFuzz_feeOnlyChangesUsdc_allPaths(uint8 kind, uint256 takerFee, uint256 makerFee) public {
        kind = kind % 6;
        uint256[6] memory takerMax = [uint256(20_000), 20_000, 20_000, 15_000, 25_000, 25_000];
        takerFee = bound(takerFee, 0, takerMax[kind]);
        makerFee = bound(makerFee, 0, kind < 4 ? 15_000 : 25_000);
        uint256 makers = kind < 4 ? 2 : 1;

        uint256 snapshot = vm.snapshot();
        Outcome memory free = _runWithFees(kind, 0, 0);
        vm.revertTo(snapshot);
        Outcome memory paid = _runWithFees(kind, takerFee, makerFee);

        assertEq(free.balances.user1 - paid.balances.user1, takerFee, "taker USDC");
        assertEq(free.balances.user2 - paid.balances.user2, makerFee, "maker USDC");
        if (makers == 2) assertEq(free.balances.user3 - paid.balances.user3, makerFee, "second maker USDC");
        assertEq(paid.balances.receiver - free.balances.receiver, takerFee + makerFee * makers, "receiver");
        assertEq(paid.wcolSupply, free.wcolSupply, "fees never become WCOL");
        for (uint256 i = 0; i < 3; i++) {
            assertEq(paid.shares[i], free.shares[i], "shares");
        }
    }

    /*//////////////////////////////////////////////////////////////
                        CAP BASIS
    //////////////////////////////////////////////////////////////*/

    /// One taker order split across a SINGLE group (through the exchange) and a CROSS group: each part is
    /// capped on its own cash (0.50 spent on the SINGLE part, 0.40 on the cross part).
    function test_hybrid_singlePlusCross_perPartCaps() public {
        CrossMatch memory m = _singlePlusCross();

        m.takerFeeAmounts[1] = 20_001;
        vm.expectRevert(IFeesEE.FeeExceedsMaxRate.selector);
        _hybrid(adapter, m);

        m.takerFeeAmounts[1] = 20_000;
        m.takerFeeAmounts[0] = 25_001;
        vm.expectRevert(IFeesEE.FeeExceedsMaxRate.selector);
        _hybrid(adapter, m);

        m.takerFeeAmounts[0] = 25_000;
        uint256 receiverBefore = usdc.balanceOf(feeReceiver);
        _hybrid(adapter, m);
        assertEq(usdc.balanceOf(feeReceiver) - receiverBefore, 25_000 + 20_000 + 25_000, "taker fees + SINGLE maker fee");
        _assertNoFeeLeftovers();
    }

    /// LONG makers pay 0.60 + 0.60 against a taker paying 0.10: the 0.30 surplus refunded exceeds what the
    /// taker paid, so it spends nothing net and any non-zero taker fee is over the cap.
    function test_crossTakerBuy_surplusAboveTakerPayment_netClampsToZero() public {
        CrossMatch memory m = _longTakerBuyAt(0.10e6, 0.60e6);

        m.takerFeeAmounts[0] = 1;
        vm.expectRevert(IFeesEE.FeeExceedsMaxRate.selector);
        _hybrid(adapter, m);

        m.takerFeeAmounts[0] = 0;
        uint256 before = usdc.balanceOf(user1);
        _hybrid(adapter, m);
        assertEq(usdc.balanceOf(user1) - before, 0.30e6 - 0.10e6, "taker: refund - pay");
        _assertNoFeeLeftovers();
    }

    /// Every taker type (LONG/SHORT x BUY/SELL) against every mix of maker sides (both buy, both sell, one of each),
    /// with fills that don't divide evenly: the taker's cap is exactly 5% of the USDC it actually spends (BUY) or
    /// receives (SELL). Bits of `shape`: 0 SHORT, 1 taker sells, 2 / 3 first / second maker sells.
    function testFuzz_takerCap_symmetricBasis_anyMakerMix(uint8 shape, uint256 fill) public {
        bool takerBuys = shape & 2 == 0;
        fill = bound(fill, 1_000, 1e6);
        CrossMatch memory m = _mixedCross(shape, fill);

        uint256 snapshot = vm.snapshot();
        uint256 before = usdc.balanceOf(user1);
        _hybrid(adapter, m);
        uint256 cash = takerBuys ? before - usdc.balanceOf(user1) : usdc.balanceOf(user1) - before;
        vm.revertTo(snapshot);

        // Cap on min(cash, shares - cash) with shares = fill, so a taker and its complement are capped the same.
        uint256 complement = fill > cash ? fill - cash : 0;
        uint256 cap = (complement < cash ? complement : cash) * 500 / 10_000;
        m.takerFeeAmounts[0] = cap + 1;
        vm.expectRevert(IFeesEE.FeeExceedsMaxRate.selector);
        _hybrid(adapter, m);

        m.takerFeeAmounts[0] = cap;
        _hybrid(adapter, m);
        if (takerBuys) assertEq(before - usdc.balanceOf(user1), cash + cap, "taker BUY: spend + fee");
        else assertEq(usdc.balanceOf(user1) - before, cash - cap, "taker SELL: proceeds - fee");
        _assertNoFeeLeftovers();
    }

    /// Strays already in the adapter (WCOL to the taker, USDC to the fee receiver) do not change the taker's cap.
    function test_crossStray_capUnchanged() public {
        CrossMatch memory m = _longTakerBuy(0.50e6);
        _strayWcol(address(adapter), 5e6);
        _strayUsdc(address(adapter), 3e6);

        _setFees(m, 20_001, 0, 0);
        vm.expectRevert(IFeesEE.FeeExceedsMaxRate.selector);
        _hybrid(adapter, m);

        _setFees(m, 20_000, 0, 0);
        uint256 before = usdc.balanceOf(user1);
        uint256 receiverBefore = usdc.balanceOf(feeReceiver);
        _hybrid(adapter, m);
        assertEq(usdc.balanceOf(user1) - before, 0.10e6 + 5e6 - 0.50e6 - 20_000, "taker: surplus + stray WCOL - pay - fee");
        assertEq(usdc.balanceOf(feeReceiver) - receiverBefore, 20_000 + 3e6, "receiver: fee + stray USDC");
        _assertNoFeeLeftovers();
    }

    /// With the cap off, a SELL fee is still bounded by the seller's proceeds (a maker selling YES at 0.30).
    function test_crossMakerSell_feeAboveProceeds_reverts() public {
        ctfExchange.setMaxFeeRate(0);
        CrossMatch memory m = _shortTakerBuy();
        _setFees(m, 0, 300_001, 0);
        vm.expectRevert(ITradingEE.FeeExceedsProceeds.selector);
        _hybrid(adapter, m);
    }

    /// With the cap off, the taker's SELL fee is still bounded by its proceeds (0.60).
    function test_crossTakerSell_feeAboveProceeds_reverts() public {
        ctfExchange.setMaxFeeRate(0);
        CrossMatch memory m = _longTakerSell();
        _setFees(m, 600_001, 0, 0);
        vm.expectRevert(ITradingEE.FeeExceedsProceeds.selector);
        _hybrid(adapter, m);
    }

    /*//////////////////////////////////////////////////////////////
                        INPUTS AND BALANCES
    //////////////////////////////////////////////////////////////*/

    function test_hybrid_mismatchedFeeArrays_revert() public {
        CrossMatch memory m = _shape(0);

        uint256[] memory takerFees = m.takerFeeAmounts;
        m.takerFeeAmounts = new uint256[](2);
        vm.expectRevert(ITradingEE.MismatchedArrayLengths.selector);
        _hybrid(adapter, m);

        m.takerFeeAmounts = takerFees;
        m.makers[0].makerFeeAmounts = new uint256[](1);
        vm.expectRevert(ITradingEE.MismatchedArrayLengths.selector);
        _hybrid(adapter, m);
    }

    /// A group's fill and fee arrays need exactly one entry per order: extra entries are not silently ignored, and
    /// missing ones revert with a named error instead of an out-of-bounds panic.
    function test_crossGroup_arraysMustMatchOrderCount() public {
        CrossMatch memory m = _shape(0);
        uint256[] memory fills = m.makers[0].makerFillAmounts;

        uint256[] memory tooMany = new uint256[](3);
        (tooMany[0], tooMany[1], tooMany[2]) = (fills[0], fills[1], fills[1]);
        m.makers[0].makerFillAmounts = tooMany;
        m.makers[0].makerFeeAmounts = new uint256[](3);
        vm.expectRevert(ITradingEE.MismatchedArrayLengths.selector);
        _hybrid(adapter, m);

        m.makers[0].makerFillAmounts = _single(fills[0]);
        m.makers[0].makerFeeAmounts = new uint256[](1);
        vm.expectRevert(ITradingEE.MismatchedArrayLengths.selector);
        _hybrid(adapter, m);

        // Control: one entry per order settles
        m.makers[0].makerFillAmounts = fills;
        m.makers[0].makerFeeAmounts = new uint256[](2);
        _hybrid(adapter, m);
    }

    /// A cross-match buyer whose allowance covers its cash but not its fee makes the match revert.
    function test_crossBuyerLacksFeeUsdc_reverts() public {
        CrossMatch memory m = _shape(0);
        vm.prank(user2);
        usdc.approve(address(adapter), 0.30e6);

        _setFees(m, 0, 15_000, 0);
        vm.expectRevert();
        _hybrid(adapter, m);

        _setFees(m, 0, 0, 0); // control: the cash alone is covered
        _hybrid(adapter, m);
    }

    /*//////////////////////////////////////////////////////////////
                        SINGLE GROUPS (THROUGH THE EXCHANGE)
    //////////////////////////////////////////////////////////////*/

    /// SINGLE groups are settled by the exchange, which pays the same fee receiver; the adapter and the vault
    /// receive nothing. Taker BUY/SELL on YES and NO.
    function test_single_feesGoToReceiver_allSides() public {
        for (uint256 i = 0; i < 4; i++) {
            uint256 snapshot = vm.snapshot();
            bool takerBuys = i < 2;
            CrossMatch memory m = _singleMatch(takerBuys, i % 2 == 0);
            _applyFees(m, 25_000, 25_000);

            Balances memory b = _balances();
            uint256 vaultBefore = usdc.balanceOf(vault);
            _hybrid(adapter, m);
            Balances memory a = _balances();

            if (takerBuys) {
                assertEq(b.user1 - a.user1, 0.50e6 + 25_000, "taker BUY: pay + fee");
                assertEq(a.user2 - b.user2, 0.50e6 - 25_000, "maker SELL: proceeds - fee");
            } else {
                assertEq(a.user1 - b.user1, 0.50e6 - 25_000, "taker SELL: proceeds - fee");
                assertEq(b.user2 - a.user2, 0.50e6 + 25_000, "maker BUY: pay + fee");
            }
            assertEq(a.receiver - b.receiver, 50_000, "receiver");
            assertEq(usdc.balanceOf(vault), vaultBefore, "vault untouched");
            _assertNoFeeLeftovers();
            vm.revertTo(snapshot);
        }
    }

    /// Two SINGLE makers in one hybrid call: their fees and both of the taker's fees reach the receiver.
    function test_single_multipleMakers_feesToReceiver() public {
        dealERC1155(address(ctf), user2, yesPositionId, 5e6);
        dealERC1155(address(ctf), user3, yesPositionId, 5e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yesPositionId, 0, 1e6, 2e6, questionId, 0, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](2);
        m.makers[0] = _singleSell(user2, _user2PK);
        m.makers[1] = _singleSell(user3, _user3PK);
        m.takerFillAmounts = _pair(0.50e6, 0.50e6);
        m.takerFeeAmounts = _pair(25_000, 25_000);

        uint256 receiverBefore = usdc.balanceOf(feeReceiver);
        _hybrid(adapter, m);
        assertEq(usdc.balanceOf(feeReceiver) - receiverBefore, 100_000, "two maker fees + taker fees");
        _assertNoFeeLeftovers();
    }

    /*//////////////////////////////////////////////////////////////
                        HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Taker BUY YES0 at 0.50 for 2 shares: one share against a SINGLE seller of YES0 at 0.50 (user2),
    /// one share in a LONG cross-match against user3 and a fourth user buying YES1/YES2 at 0.30.
    function _singlePlusCross() internal returns (CrossMatch memory m) {
        (bytes32[3] memory q, uint256[3] memory yes,) = _threeQuestions();
        uint256 user4PK = 0x4444;
        address user4 = vm.addr(user4PK);
        deal(address(usdc), user4, 10e6);
        vm.prank(user4);
        usdc.approve(address(adapter), type(uint256).max);
        dealERC1155(address(ctf), user2, yes[0], 5e6);

        m.taker = _createAndSignOrder(user1, yes[0], 0, 1e6, 2e6, q[0], 0, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](2);
        m.makers[0] = _singleSell(user2, _user2PK);
        m.makers[1].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[1].orders = new OrderIntent[](2);
        m.makers[1].orders[0] = _createAndSignOrder(user3, yes[1], 0, 0.30e6, 1e6, q[1], 0, _user3PK);
        m.makers[1].orders[1] = _createAndSignOrder(user4, yes[2], 0, 0.30e6, 1e6, q[2], 0, user4PK);
        m.makers[1].makerFillAmounts = _pair(0.30e6, 0.30e6);
        m.makers[1].makerFeeAmounts = _pair(0, 0);
        m.takerFillAmounts = _pair(0.50e6, 0.50e6);
        m.takerFeeAmounts = _pair(25_000, 20_000);
    }

    /// @dev A 3-question cross-match of `fill` shares (`shape` bits as in testFuzz_takerCap_isActualCash_anyMakerMix):
    /// user1 is the taker (YES price 0.50 LONG, 0.30 SHORT), user2 and user3 the makers (YES price 0.30 each).
    /// Prices sum to 1.10 (LONG) or 0.90 (SHORT): at exactly 1.00 a fill that is not round leaves the split a few
    /// units short after rounding.
    function _mixedCross(uint8 shape, uint256 fill) internal returns (CrossMatch memory m) {
        (bytes32[3] memory q,,) = _threeQuestions();
        _backCtf(10e6);
        bool isLong = shape & 1 == 0;
        uint256 takerMaking;
        (m.taker, takerMaking) = _participant(Leg(0, q[0], isLong, shape & 2 == 0, isLong ? 0.50e6 : 0.30e6, fill));
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](2);
        m.makers[0].makerFillAmounts = new uint256[](2);
        (m.makers[0].orders[0], m.makers[0].makerFillAmounts[0]) =
            _participant(Leg(1, q[1], isLong, shape & 4 == 0, 0.30e6, fill));
        (m.makers[0].orders[1], m.makers[0].makerFillAmounts[1]) =
            _participant(Leg(2, q[2], isLong, shape & 8 == 0, 0.30e6, fill));
        m.makers[0].makerFeeAmounts = _pair(0, 0);
        m.takerFillAmounts = _single(takerMaking);
        m.takerFeeAmounts = _single(0);
    }

    /// @dev A SINGLE group: `maker` sells one YES0 at 0.50 with a 25_000 fee
    function _singleSell(address maker, uint256 pk) internal returns (ICrossMatchingAdapter.MakerOrder memory g) {
        g.orderType = ICrossMatchingAdapter.OrderType.SINGLE;
        g.orders = new OrderIntent[](1);
        g.orders[0] = _createAndSignOrder(maker, yesPositionId, 1, 1e6, 0.50e6, questionId, 1, pk);
        g.makerFillAmounts = _single(1e6);
        g.makerFeeAmounts = _single(25_000);
    }

    /// @dev Runs fuzz path `kind` (0-3 cross shapes, 4-5 SINGLE taker BUY/SELL) with the given fees
    function _runWithFees(uint256 kind, uint256 takerFee, uint256 makerFee) internal returns (Outcome memory o) {
        CrossMatch memory m = kind < 4 ? _shape(kind) : _singleMatch(kind == 4, true);
        _applyFees(m, takerFee, makerFee);
        _hybrid(adapter, m);
        o.balances = _balances();
        o.wcolSupply = wcol.totalSupply();
        o.shares = _shares(m);
        _assertNoFeeLeftovers();
    }

    /// @dev Taker fee and the two makers' fees of a single-group cross shape
    function _setFees(CrossMatch memory m, uint256 takerFee, uint256 makerFeeA, uint256 makerFeeB) internal pure {
        m.takerFeeAmounts[0] = takerFee;
        m.makers[0].makerFeeAmounts[0] = makerFeeA;
        m.makers[0].makerFeeAmounts[1] = makerFeeB;
    }

    /// @dev The same fee for the taker and for every maker
    function _applyFees(CrossMatch memory m, uint256 takerFee, uint256 makerFee) internal pure {
        for (uint256 i = 0; i < m.takerFeeAmounts.length; i++) {
            m.takerFeeAmounts[i] = takerFee;
        }
        for (uint256 g = 0; g < m.makers.length; g++) {
            for (uint256 i = 0; i < m.makers[g].makerFeeAmounts.length; i++) {
                m.makers[g].makerFeeAmounts[i] = makerFee;
            }
        }
    }

    function _balances() internal view returns (Balances memory b) {
        b.user1 = usdc.balanceOf(user1);
        b.user2 = usdc.balanceOf(user2);
        b.user3 = usdc.balanceOf(user3);
        b.receiver = usdc.balanceOf(feeReceiver);
    }

    /// @dev Each party's balance of the token its order trades
    function _shares(CrossMatch memory m) internal view returns (uint256[3] memory s) {
        s[0] = ctf.balanceOf(user1, m.taker.tokenId);
        s[1] = ctf.balanceOf(user2, m.makers[0].orders[0].tokenId);
        if (m.makers[0].orders.length > 1) s[2] = ctf.balanceOf(user3, m.makers[0].orders[1].tokenId);
    }

    /// @dev Fees never sit in the adapter and never reach the receiver as WCOL
    function _assertNoFeeLeftovers() internal {
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter USDC");
        assertEq(wcol.balanceOf(address(adapter)), 0, "adapter WCOL");
        assertEq(wcol.balanceOf(feeReceiver), 0, "receiver WCOL");
    }
}
