// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {WrappedCollateral} from "src/WrappedCollateral.sol";

/// @notice Cross-matches mint unbacked WCOL mid-call. These tests pin that every cross-match burns exactly
/// what it minted, and that the adapter ends empty: WCOL left in it goes to that match's taker, USDC to the fee
/// receiver (a match never leaves USDC behind, so any found was sent by mistake).
contract CrossMatchingAdapterWcolSafetyTest is CrossMatchingAdapterTestBase {
    /// LONG taker BUY at 0.50 against makers at 0.30 + 0.30: 0.10 surplus. WCOL already in the adapter goes to
    /// the taker along with the surplus; USDC already in the adapter goes to the fee receiver.
    function test_long_strays_wcolToTaker_usdcToReceiver() public {
        CrossMatch memory m = _longTakerBuy(0.50e6);
        _strayUsdc(address(adapter), 7e6);
        _strayWcol(address(adapter), 5e6);

        uint256 before = usdc.balanceOf(user1);
        uint256 receiverBefore = usdc.balanceOf(feeReceiver);
        _hybrid(adapter, m);

        assertEq(usdc.balanceOf(user1), before - 0.50e6 + 0.10e6 + 5e6, "taker: pay - surplus refund + stray WCOL");
        assertEq(usdc.balanceOf(feeReceiver) - receiverBefore, 7e6, "receiver: stray USDC");
        _assertAdapterEmpty();
    }

    /// SHORT taker SELL (exact): USDC already in the adapter goes to the fee receiver, not the taker.
    function test_short_strayUsdc_toFeeReceiver() public {
        CrossMatch memory m = _shortTakerSell();
        _strayUsdc(address(adapter), 3e6);

        uint256 before = usdc.balanceOf(user1);
        uint256 receiverBefore = usdc.balanceOf(feeReceiver);
        _hybrid(adapter, m);

        assertEq(usdc.balanceOf(user1), before + 0.30e6, "taker: proceeds only");
        assertEq(usdc.balanceOf(feeReceiver) - receiverBefore, 3e6, "receiver: stray USDC");
        _assertAdapterEmpty();
    }

    /// WCOL already in the adapter goes to a SELL taker along with its proceeds, and the adapter ends empty.
    function test_sellTaker_strayWcol_goesToTaker() public {
        for (uint256 kind = 1; kind <= 3; kind += 2) {
            uint256 snapshot = vm.snapshot();
            CrossMatch memory m = _shape(kind);
            _strayWcol(address(adapter), 2e6);

            uint256 before = usdc.balanceOf(user1);
            _hybrid(adapter, m);

            uint256 proceeds = kind == 1 ? 0.60e6 : 0.30e6;
            assertEq(usdc.balanceOf(user1), before + proceeds + 2e6, "taker: proceeds + stray");
            _assertAdapterEmpty();
            vm.revertTo(snapshot);
        }
    }

    /// Every cross-match shape ends with the adapter holding no WCOL and no USDC, even with a stray present.
    function test_crossMatch_endsWithZeroWcolAndUsdc() public {
        for (uint256 kind = 0; kind < 4; kind++) {
            uint256 snapshot = vm.snapshot();
            CrossMatch memory m = _shape(kind);
            _strayUsdc(address(adapter), 1);
            _hybrid(adapter, m);
            _assertAdapterEmpty();
            vm.revertTo(snapshot);
        }
    }

    /// The adapter burns exactly the unbacked WCOL it minted, once, within the same call. Only the adapter
    /// ever calls WrappedCollateral.burn (the NegRisk adapters mint and release during conversions, by design).
    /// Minted per shape: LONG = the sellers' payAmounts; SHORT = fill + the sellers' counterPayAmounts.
    function test_adapterBurnsWhatItMints_longTakerBuy() public {
        _assertBurnsWhatItMints(0, 0); // no sellers: nothing minted, nothing burned
    }

    function test_adapterBurnsWhatItMints_longTakerSell() public {
        _assertBurnsWhatItMints(1, 0.40e6); // taker sells NO at YES-price 0.40
    }

    function test_adapterBurnsWhatItMints_shortTakerBuy() public {
        _assertBurnsWhatItMints(2, 1e6 + 0.70e6 + 0.70e6); // fill + two sellers of YES at 0.30
    }

    function test_adapterBurnsWhatItMints_shortTakerSell() public {
        _assertBurnsWhatItMints(3, 1e6 + 0.70e6 + 0.70e6 + 0.60e6); // fill + sellers at 0.30, 0.30, 0.40
    }

    function _assertBurnsWhatItMints(uint256 kind, uint256 minted) internal {
        CrossMatch memory m = _shape(kind);
        if (minted == 0) {
            vm.expectCall(address(wcol), abi.encodeWithSelector(WrappedCollateral.burn.selector), 0);
        } else {
            vm.expectCall(address(wcol), abi.encodeCall(WrappedCollateral.mint, (minted)));
            vm.expectCall(address(wcol), abi.encodeCall(WrappedCollateral.burn, (minted)), 1);
        }
        _hybrid(adapter, m);
        _assertAdapterEmpty();
    }

    function _assertAdapterEmpty() internal {
        assertEq(wcol.balanceOf(address(adapter)), 0, "adapter WCOL");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter USDC");
    }
}
