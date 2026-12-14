// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {ICrossMatchingAdapter} from "src/interfaces/ICrossMatchingAdapter.sol";
import {WrappedCollateral} from "src/WrappedCollateral.sol";
import {OrderIntent} from "lib/ctf-exchange/src/exchange/libraries/OrderStructs.sol";
import {HostileMaker} from "src/test/mock/HostileMaker.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice Every cross-match settles exactly, on every path. Each party's USDC and shares move by what its own
/// price and fee say, and the fee receiver gets exactly the fees plus any stray USDC. The adapter ends holding
/// nothing, and burns exactly the unbacked WCOL it minted. The same holds with a maker that misbehaves mid-call.
contract CrossMatchingAdapterInvariantsTest is CrossMatchingAdapterTestBase {
    event FeeCharged(address indexed receiver, uint256 amount);

    /// @dev Fuzz input. Bits of `shape`: 0 SHORT, 1 taker sells, 2 / 3 first / second maker sells.
    /// c0-c2 are the participants' YES prices in cents.
    struct Params {
        uint8 shape;
        uint256 fill;
        uint256 c0;
        uint256 c1;
        uint256 c2;
        uint256 takerFee;
        uint256 makerFee1;
        uint256 makerFee2;
        uint256 strayUsdc;
        uint256 strayWcol;
    }

    /// @dev What one match must do. Index 0 is the taker (user1); 1 and 2 are the makers (user2, user3).
    struct Expected {
        int256[3] usdc;
        uint256[3] tokenIds;
        bool[3] buys;
        uint256 fill;
        uint256 receiver;
        uint256 fees; // the fees charged; the receiver can also get stray or donated USDC on top
        uint256 minted; // unbacked WCOL the adapter mints, and must burn
        uint256[6] positions; // every position of the market; the adapter may keep none
        bool skipMaker1Usdc; // a hostile maker moves its own USDC mid-call
    }

    struct Balances {
        uint256[3] usdc;
        uint256[3] shares;
        uint256 receiver;
        uint256 vault;
    }

    /// LONG or SHORT, taker and each maker buying or selling, random prices, fills (round or not), fees up to the
    /// cap, and USDC / WCOL already sitting in the adapter.
    function testFuzz_conservation_allPaths(Params memory p) public {
        (CrossMatch memory m, Expected memory e) = _randomCross(p);
        p.strayUsdc = bound(p.strayUsdc, 0, 5e6);
        p.strayWcol = bound(p.strayWcol, 0, 5e6);
        if (p.strayUsdc > 0) _strayUsdc(address(adapter), p.strayUsdc);
        if (p.strayWcol > 0) _strayWcol(address(adapter), p.strayWcol);
        e.usdc[0] += int256(p.strayWcol); // stray WCOL goes to the taker
        e.receiver += p.strayUsdc; // stray USDC goes to the fee receiver

        _settleAndCheck(m, e);
    }

    /// LONG, taker BUY at 0.50 against two YES buyers at 0.30. The first buyer is hostile: when its shares arrive it
    /// moves its own funds, donates 1 USDC and 1 WCOL to the adapter and tries to re-enter.
    function test_hostileMaker_midCall_long() public {
        Params memory p;
        p.shape = 0;
        p.fill = 1e6;
        (p.c0, p.c1, p.c2) = (50, 30, 30);
        _checkWithHostileMaker(p);
    }

    /// SHORT, taker SELL of YES0 at 0.30; the hostile maker buys NO1 at 0.70 and the other maker sells YES2 at 0.30.
    function test_hostileMaker_midCall_short() public {
        Params memory p;
        p.shape = 1 | 2 | 8;
        p.fill = 1e6;
        (p.c0, p.c1, p.c2) = (30, 30, 30);
        _checkWithHostileMaker(p);
    }

    /*//////////////////////////////////////////////////////////////
                        HELPERS
    //////////////////////////////////////////////////////////////*/

    function _checkWithHostileMaker(Params memory p) internal {
        (CrossMatch memory m, Expected memory e) = _randomCross(p);
        HostileMaker hook = new HostileMaker(
            address(adapter), usdc, wcol, ctf, negRiskAdapter.getConditionId(questionId)
        );
        vm.etch(user2, address(hook).code);
        _strayWcol(user2, 2e6);
        dealERC1155(address(ctf), user2, yesPositionId, 0.5e6);
        dealERC1155(address(ctf), user2, noPositionId, 0.5e6);

        e.usdc[0] += 1e6; // the donated WCOL reaches the taker with its refund or proceeds
        e.receiver += 1e6; // the donated USDC goes to the fee receiver
        e.skipMaker1Usdc = true;
        _settleAndCheck(m, e);
    }

    function _settleAndCheck(CrossMatch memory m, Expected memory e) internal {
        _expectBurnsWhatItMints(e.minted);
        Balances memory b = _balancesOf(e);
        vm.recordLogs();
        _hybrid(adapter, m);
        Balances memory a = _balancesOf(e);
        assertEq(_feeChargedTotal(), e.fees, "FeeCharged events = fees charged");

        for (uint256 i = 0; i < 3; i++) {
            if (i != 1 || !e.skipMaker1Usdc) {
                assertEq(int256(a.usdc[i]) - int256(b.usdc[i]), e.usdc[i], "USDC");
            }
            if (e.buys[i]) assertEq(a.shares[i] - b.shares[i], e.fill, "shares bought");
            else assertEq(b.shares[i] - a.shares[i], e.fill, "shares sold");
        }
        assertEq(a.receiver - b.receiver, e.receiver, "receiver");
        assertEq(a.vault, b.vault, "vault");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter USDC");
        assertEq(wcol.balanceOf(address(adapter)), 0, "adapter WCOL");
        for (uint256 i = 0; i < 6; i++) {
            assertEq(ctf.balanceOf(address(adapter), e.positions[i]), 0, "adapter position");
        }
    }

    /// @dev The adapter mints unbacked WCOL for the sellers' side of the split and must burn exactly that, once
    function _expectBurnsWhatItMints(uint256 minted) internal {
        if (minted == 0) {
            vm.expectCall(address(wcol), abi.encodeWithSelector(WrappedCollateral.burn.selector), 0);
        } else {
            vm.expectCall(address(wcol), abi.encodeCall(WrappedCollateral.mint, (minted)));
            vm.expectCall(address(wcol), abi.encodeCall(WrappedCollateral.burn, (minted)), 1);
        }
    }

    /// @dev Sum of the adapter's FeeCharged events since vm.recordLogs, all to the fee receiver and never zero.
    /// Pins that every fee is paid as a fee: a fee left in the adapter would still reach the receiver through the
    /// USDC sweep, but without its event.
    function _feeChargedTotal() internal returns (uint256 total) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(adapter) || logs[i].topics[0] != FeeCharged.selector) continue;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), feeReceiver, "FeeCharged receiver");
            uint256 amount = abi.decode(logs[i].data, (uint256));
            assertGt(amount, 0, "FeeCharged amount");
            total += amount;
        }
    }

    function _balancesOf(Expected memory e) internal view returns (Balances memory b) {
        address[3] memory users = [user1, user2, user3];
        for (uint256 i = 0; i < 3; i++) {
            b.usdc[i] = usdc.balanceOf(users[i]);
            b.shares[i] = ctf.balanceOf(users[i], e.tokenIds[i]);
        }
        b.receiver = usdc.balanceOf(feeReceiver);
        b.vault = usdc.balanceOf(vault);
    }

    /// @dev A 3-question cross-match built from `p`, and what it must do
    function _randomCross(Params memory p) internal returns (CrossMatch memory m, Expected memory e) {
        (bytes32[3] memory q, uint256[3] memory yes, uint256[3] memory no) = _threeQuestions();
        _backCtf(10e6);
        bool isLong = p.shape & 1 == 0;
        e.fill = bound(p.fill, 1_000, 1e6);
        uint256[3] memory prices = _prices(p, isLong, e.fill);
        for (uint256 i = 0; i < 3; i++) {
            e.positions[2 * i] = yes[i];
            e.positions[2 * i + 1] = no[i];
            e.buys[i] = p.shape & (2 << i) == 0;
        }

        uint256 takerMaking;
        (m.taker, takerMaking) = _participant(Leg(0, q[0], isLong, e.buys[0], prices[0], e.fill));
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](2);
        m.makers[0].makerFillAmounts = new uint256[](2);
        m.makers[0].makerFeeAmounts = new uint256[](2);
        for (uint256 i = 1; i < 3; i++) {
            (m.makers[0].orders[i - 1], m.makers[0].makerFillAmounts[i - 1]) =
                _participant(Leg(i, q[i], isLong, e.buys[i], prices[i], e.fill));
        }
        m.takerFillAmounts = _single(takerMaking);
        m.takerFeeAmounts = new uint256[](1);
        e.tokenIds = [m.taker.tokenId, m.makers[0].orders[0].tokenId, m.makers[0].orders[1].tokenId];

        uint256 makersIn = _makerExpectations(p, e, m, prices, isLong);
        _takerExpectations(p, e, m, makersIn, isLong);
    }

    /// @dev YES prices (1e6 scale). LONG needs them to sum to at least 1.00 and SHORT to at most 1.00. A fill that
    /// isn't a multiple of 100 rounds the cash amounts down, so it gets a cent of slack.
    function _prices(Params memory p, bool isLong, uint256 fill) internal view returns (uint256[3] memory prices) {
        uint256 slack = fill % 100 == 0 ? 0 : 1;
        uint256 c0;
        uint256 c1;
        uint256 c2;
        if (isLong) {
            c1 = bound(p.c1, 1, 98);
            c2 = bound(p.c2, 1, 98);
            c0 = bound(p.c0, c1 + c2 >= 100 + slack ? 1 : 100 + slack - c1 - c2, 99);
        } else {
            c1 = bound(p.c1, 1, 49);
            c2 = bound(p.c2, 1, 49);
            c0 = bound(p.c0, 1, 100 - slack - c1 - c2);
        }
        prices = [c0 * 1e4, c1 * 1e4, c2 * 1e4];
    }

    /// @dev Each maker pays (BUY) or receives (SELL) its own price's cash, and its fee on top or out of it.
    /// Returns what the makers cover of the set: a YES-side maker its payAmount, a NO-side one fill minus its cash.
    function _makerExpectations(
        Params memory p,
        Expected memory e,
        CrossMatch memory m,
        uint256[3] memory prices,
        bool isLong
    ) internal view returns (uint256 makersIn) {
        uint256[2] memory feeSeeds = [p.makerFee1, p.makerFee2];
        for (uint256 i = 0; i < 3; i++) {
            bool isYes = isLong == e.buys[i];
            uint256 cash = (isYes ? prices[i] : 1e6 - prices[i]) * e.fill / 1e6;
            // Unbacked WCOL is minted for every seller: a selling maker what merging its shares returns after paying
            // it (fill - its cash); a selling taker its own price's cash (LONG payAmount, SHORT counterPayAmount)
            if (!e.buys[i]) {
                e.minted += i == 0 ? (isLong ? prices[i] : 1e6 - prices[i]) * e.fill / 1e6 : e.fill - cash;
            }
            if (i == 0) continue;

            // Symmetric cap: min(cash, shares - cash) with shares = e.fill (cash <= e.fill since price <= 1e6)
            uint256 fee = bound(feeSeeds[i - 1], 0, (cash < e.fill - cash ? cash : e.fill - cash) * 500 / 10_000);
            m.makers[0].makerFeeAmounts[i - 1] = fee;
            e.usdc[i] = e.buys[i] ? -int256(cash + fee) : int256(cash) - int256(fee);
            e.receiver += fee;
            e.fees += fee;
            makersIn += isYes ? cash : e.fill - cash;
        }
        if (!isLong) e.minted += e.fill; // SHORT also mints the fill that mergeAllYesTokens pays back
    }

    /// @dev A LONG SELL or SHORT BUY taker trades against the makers' side; a LONG BUY or SHORT SELL taker against
    /// the rest of the set. A LONG BUY taker can come out ahead when the makers alone cover more than the set.
    function _takerExpectations(
        Params memory p,
        Expected memory e,
        CrossMatch memory m,
        uint256 makersIn,
        bool isLong
    ) internal view {
        int256 cash = (!e.buys[0]) == isLong ? int256(makersIn) : int256(e.fill) - int256(makersIn);
        // Symmetric cap: min(cash, shares - cash) with shares = e.fill, clamped (cash can exceed e.fill above par)
        uint256 ucash = cash > 0 ? uint256(cash) : 0;
        uint256 basis = e.fill > ucash ? (e.fill - ucash < ucash ? e.fill - ucash : ucash) : 0;
        uint256 fee = bound(p.takerFee, 0, basis * 500 / 10_000);
        m.takerFeeAmounts[0] = fee;
        e.usdc[0] = e.buys[0] ? -cash - int256(fee) : cash - int256(fee);
        e.receiver += fee;
        e.fees += fee;
    }
}
