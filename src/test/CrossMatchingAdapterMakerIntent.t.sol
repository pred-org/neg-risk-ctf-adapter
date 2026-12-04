// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {ICrossMatchingAdapter} from "src/interfaces/ICrossMatchingAdapter.sol";
import {OrderIntent} from "lib/ctf-exchange/src/exchange/libraries/OrderStructs.sol";

/// @notice A cross group settles every order by the taker's intent (LONG or SHORT), so every maker must have the same
/// intent. A maker of the other intent would otherwise pay or receive the complement of the price it signed: with
/// the token it needs already sitting in the adapter, a LONG "buy NO at 0.10" maker in a LONG group was charged 0.90,
/// and a LONG "buy YES at 0.20" maker in a SHORT group was charged 0.80. Each case below plants that token, so the
/// only thing stopping the match is the intent check.
contract CrossMatchingAdapterMakerIntentTest is CrossMatchingAdapterTestBase {
    bytes32[3] q;
    uint256[3] yes;
    uint256[3] no;

    /// LONG group: taker BUYs YES0 at 0.05, a SHORT maker BUYs NO1 paying 0.10 (YES price 0.90), a LONG maker BUYs
    /// YES2 at 0.05. NO1 is planted in the adapter.
    function test_longGroup_shortBuyMaker_reverts() public {
        (q, yes, no) = _threeQuestions();
        dealERC1155(address(ctf), address(adapter), no[1], 1e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, 0.05e6, 1e6, q[0], 0, _user1PK);
        m.makers = _group(
            _createAndSignOrder(user2, no[1], 0, 0.10e6, 1e6, q[1], 1, _user2PK), // SHORT BUY NO1
            _createAndSignOrder(user3, yes[2], 0, 0.05e6, 1e6, q[2], 0, _user3PK), // LONG BUY YES2
            0.10e6,
            0.05e6
        );
        m.takerFillAmounts = _single(0.05e6);
        m.takerFeeAmounts = _single(0);
        _expectIntentRevert(m, user2);
    }

    /// LONG group with a SHORT seller: taker BUYs YES0 at 0.40, a LONG maker BUYs YES1 at 0.30, a SHORT maker SELLs
    /// YES2 at 0.30. YES2 is planted in the adapter.
    function test_longGroup_shortSellMaker_reverts() public {
        (q, yes, no) = _threeQuestions();
        dealERC1155(address(ctf), user3, yes[2], 1e6);
        dealERC1155(address(ctf), address(adapter), yes[2], 1e6);
        _backCtf(10e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 0, 0.40e6, 1e6, q[0], 0, _user1PK);
        m.makers = _group(
            _createAndSignOrder(user2, yes[1], 0, 0.30e6, 1e6, q[1], 0, _user2PK), // LONG BUY YES1
            _createAndSignOrder(user3, yes[2], 1, 1e6, 0.30e6, q[2], 1, _user3PK), // SHORT SELL YES2
            0.30e6,
            1e6
        );
        m.takerFillAmounts = _single(0.40e6);
        m.takerFeeAmounts = _single(0);
        _expectIntentRevert(m, user3);
    }

    /// SHORT group: taker SELLs YES0 at 0.40, a SHORT maker SELLs YES1 at 0.40, a LONG maker
    /// BUYs YES2 at 0.20 (signed cost 0.20). YES2 is planted in the adapter.
    function test_shortGroup_longBuyMaker_reverts() public {
        (q, yes, no) = _threeQuestions();
        dealERC1155(address(ctf), user1, yes[0], 1e6);
        dealERC1155(address(ctf), user2, yes[1], 1e6);
        dealERC1155(address(ctf), address(adapter), yes[2], 1e6);
        _backCtf(10e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, yes[0], 1, 1e6, 0.40e6, q[0], 1, _user1PK); // SHORT SELL YES0
        m.makers = _group(
            _createAndSignOrder(user2, yes[1], 1, 1e6, 0.40e6, q[1], 1, _user2PK), // SHORT SELL YES1
            _createAndSignOrder(user3, yes[2], 0, 0.20e6, 1e6, q[2], 0, _user3PK), // LONG BUY YES2
            1e6,
            0.20e6
        );
        m.takerFillAmounts = _single(1e6);
        m.takerFeeAmounts = _single(0);
        _expectIntentRevert(m, user3);
    }

    /// SHORT group with a LONG seller: taker BUYs NO0 (YES price 0.40), a SHORT maker SELLs YES1 at 0.25, a LONG
    /// maker SELLs NO2 (YES price 0.25). NO2 is planted in the adapter.
    function test_shortGroup_longSellMaker_reverts() public {
        (q, yes, no) = _threeQuestions();
        dealERC1155(address(ctf), user2, yes[1], 1e6);
        dealERC1155(address(ctf), user3, no[2], 1e6);
        dealERC1155(address(ctf), address(adapter), no[2], 1e6);
        _backCtf(10e6);
        CrossMatch memory m;
        m.taker = _createAndSignOrder(user1, no[0], 0, 0.60e6, 1e6, q[0], 1, _user1PK); // SHORT BUY NO0
        m.makers = _group(
            _createAndSignOrder(user2, yes[1], 1, 1e6, 0.25e6, q[1], 1, _user2PK), // SHORT SELL YES1
            _createAndSignOrder(user3, no[2], 1, 1e6, 0.75e6, q[2], 0, _user3PK), // LONG SELL NO2
            1e6,
            1e6
        );
        m.takerFillAmounts = _single(0.60e6);
        m.takerFeeAmounts = _single(0);
        _expectIntentRevert(m, user3);
    }

    /// @dev The match reverts SideNotSupported, and the opposite-intent maker's USDC is untouched
    function _expectIntentRevert(CrossMatch memory m, address maker) internal {
        uint256 makerUsdc = usdc.balanceOf(maker);
        vm.expectRevert(ICrossMatchingAdapter.SideNotSupported.selector);
        _hybrid(adapter, m);
        assertEq(usdc.balanceOf(maker), makerUsdc, "maker not charged");
    }

    function _group(OrderIntent memory a, OrderIntent memory b, uint256 fillA, uint256 fillB)
        internal
        pure
        returns (ICrossMatchingAdapter.MakerOrder[] memory g)
    {
        g = new ICrossMatchingAdapter.MakerOrder[](1);
        g[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        g[0].orders = new OrderIntent[](2);
        g[0].orders[0] = a;
        g[0].orders[1] = b;
        g[0].makerFillAmounts = _pair(fillA, fillB);
        g[0].makerFeeAmounts = _pair(0, 0);
    }
}
