// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {IUserPausableEE} from "lib/ctf-exchange/src/exchange/interfaces/IUserPausable.sol";

/// @notice A user's on-chain pause (UserPausable on the exchange) also stops its orders on the adapter: cross-match
/// orders are validated through the exchange's performOrderChecks, SINGLE orders through matchOrders. The pause only
/// takes effect `userPauseBlockInterval` blocks after it is requested, so a match already in flight still settles.
contract CrossMatchingAdapterGhostFillTest is CrossMatchingAdapterTestBase {
    /// LONG cross-match; one maker pauses. One block before the pause takes effect the match settles; at the
    /// effective block the whole match reverts and nothing moves.
    function test_crossMatch_pausedMaker_reverts() public {
        CrossMatch memory m = _longTakerBuy(0.40e6);
        uint256 start = block.number;
        vm.prank(user3);
        ctfExchange.pauseUser();

        uint256 snapshot = vm.snapshot();
        vm.roll(start + 99);
        _hybrid(adapter, m);
        vm.revertTo(snapshot);

        vm.roll(start + 100);
        uint256[3] memory before = [usdc.balanceOf(user1), usdc.balanceOf(user2), usdc.balanceOf(user3)];
        vm.expectRevert(IUserPausableEE.UserIsPaused.selector);
        _hybrid(adapter, m);
        assertEq(usdc.balanceOf(user1), before[0], "taker USDC");
        assertEq(usdc.balanceOf(user2), before[1], "maker USDC");
        assertEq(usdc.balanceOf(user3), before[2], "paused maker USDC");
    }

    /// SHORT cross-match with the taker paused
    function test_crossMatch_pausedTaker_reverts() public {
        CrossMatch memory m = _shortTakerSell();
        vm.prank(user1);
        ctfExchange.pauseUser();
        vm.roll(block.number + 100);

        vm.expectRevert(IUserPausableEE.UserIsPaused.selector);
        _hybrid(adapter, m);
    }

    /// SINGLE group (settled by the exchange's matchOrders) with the taker paused
    function test_single_pausedTaker_reverts() public {
        CrossMatch memory m = _singleMatch(true, true);
        vm.prank(user1);
        ctfExchange.pauseUser();
        vm.roll(block.number + 100);

        vm.expectRevert(IUserPausableEE.UserIsPaused.selector);
        _hybrid(adapter, m);
    }
}
