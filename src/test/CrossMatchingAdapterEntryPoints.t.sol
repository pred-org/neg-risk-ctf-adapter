// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {ICrossMatchingAdapter} from "src/interfaces/ICrossMatchingAdapter.sol";
import {ReentrantMaker} from "src/test/mock/ReentrantMaker.sol";

/// @notice hybridMatchOrders is the only adapter entry point that moves assets, and it is guarded.
contract CrossMatchingAdapterEntryPointsTest is CrossMatchingAdapterTestBase {
    /// The cross-match functions are internal: their selectors are not in the dispatcher. Selectors are built from
    /// the current struct shapes (so they follow any change to Order, OrderIntent or MakerOrder), and the
    /// construction is checked against hybridMatchOrders' real selector, which uses the same tuples.
    function test_crossMatchFunctionsNotExternallyCallable() public {
        string memory order = "(uint256,address,address,address,uint256,uint256,bytes32,uint8,uint8,bytes)";
        string memory intent = string.concat("(uint256,uint8,", order, ",uint256,uint256)");
        string memory group = string.concat("(", intent, "[],uint8,uint256[],uint256[])");
        assertEq(
            _selector(string.concat("hybridMatchOrders(bytes32,", intent, ",", group, "[],uint256[],uint256[],uint8)")),
            adapter.hybridMatchOrders.selector,
            "selector construction out of date"
        );

        string memory crossArgs = string.concat("(bytes32,", intent, ",", group, ",uint256,uint256)");
        bytes memory code = address(adapter).code;
        assertFalse(_codeHasPush4(code, _selector(string.concat("crossMatchLongOrders", crossArgs))), "long callable");
        assertFalse(_codeHasPush4(code, _selector(string.concat("crossMatchShortOrders", crossArgs))), "short callable");
        assertTrue(_codeHasPush4(code, adapter.hybridMatchOrders.selector), "hybridMatchOrders missing (scan broken)");
    }

    function _selector(string memory signature) internal pure returns (bytes4) {
        return bytes4(keccak256(bytes(signature)));
    }

    /// A maker contract holding the operator role that re-enters hybridMatchOrders from its ERC-1155
    /// receive hook makes the whole cross-match revert: every cross-match runs under hybridMatchOrders'
    /// nonReentrant guard.
    function test_reentrantHybridFromMakerHook_reverts() public {
        CrossMatch memory m = _longTakerBuy(0.40e6); // user2 and user3 buy YES, so they receive tokens
        ReentrantMaker hook = new ReentrantMaker(ICrossMatchingAdapter(address(adapter)));
        vm.etch(user2, address(hook).code);
        adapter.addOperator(user2);

        vm.expectRevert("ReentrancyGuard: reentrant call");
        _hybrid(adapter, m);
    }

    /// @dev True if `code` contains a PUSH4 (0x63) of `sel`, i.e. the selector is in the function dispatcher.
    function _codeHasPush4(bytes memory code, bytes4 sel) internal pure returns (bool) {
        for (uint256 i = 0; i + 4 < code.length; i++) {
            if (
                code[i] == 0x63 && code[i + 1] == sel[0] && code[i + 2] == sel[1] && code[i + 3] == sel[2]
                    && code[i + 4] == sel[3]
            ) return true;
        }
        return false;
    }
}
