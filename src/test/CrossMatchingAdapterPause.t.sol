// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {IPausableEE} from "lib/ctf-exchange/src/exchange/interfaces/IPausable.sol";
import {IAuthEE} from "lib/ctf-exchange/src/exchange/interfaces/IAuth.sol";

/// @notice The admin can stop cross-matching on the adapter alone: while it is paused every hybridMatchOrders call
/// reverts, and the exchanges keep matching orders sent to them directly.
contract CrossMatchingAdapterPauseTest is CrossMatchingAdapterTestBase {
    event TradingPaused(address indexed pauser);
    event TradingUnpaused(address indexed pauser);

    function test_pause_onlyAdmin() public {
        vm.prank(user1);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        adapter.pauseTrading();

        adapter.pauseTrading();
        vm.prank(user1);
        vm.expectRevert(IAuthEE.NotAdmin.selector);
        adapter.unpauseTrading();
    }

    /// While paused, cross groups and SINGLE groups sent through the adapter revert
    function test_pause_blocksCrossAndSingleGroups() public {
        CrossMatch memory cross = _longTakerBuy(0.40e6);
        CrossMatch memory single = _singleMatch(true, true);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit TradingPaused(address(this));
        adapter.pauseTrading();
        assertTrue(adapter.paused(), "paused");

        vm.expectRevert(IPausableEE.Paused.selector);
        _hybrid(adapter, cross);
        vm.expectRevert(IPausableEE.Paused.selector);
        _hybrid(adapter, single);
    }

    /// Pausing the adapter does not pause the exchange: a match sent to it directly still settles
    function test_pause_doesNotStopExchange() public {
        CrossMatch memory single = _singleMatch(true, true);
        adapter.pauseTrading();

        uint256 before = ctf.balanceOf(user1, yesPositionId);
        ctfExchange.matchOrders(
            single.taker,
            single.makers[0].orders,
            single.takerFillAmounts[0],
            single.makers[0].makerFillAmounts,
            0,
            single.makers[0].makerFeeAmounts
        );
        assertEq(ctf.balanceOf(user1, yesPositionId) - before, 1e6, "exchange still matches");
    }

    /// Unpausing resumes cross-matching
    function test_unpause_resumesMatching() public {
        CrossMatch memory cross = _longTakerBuy(0.40e6);
        adapter.pauseTrading();

        vm.expectEmit(true, true, true, true, address(adapter));
        emit TradingUnpaused(address(this));
        adapter.unpauseTrading();
        assertFalse(adapter.paused(), "unpaused");

        _hybrid(adapter, cross);
        assertEq(ctf.balanceOf(user1, cross.taker.tokenId), 1e6, "settled");
    }
}
