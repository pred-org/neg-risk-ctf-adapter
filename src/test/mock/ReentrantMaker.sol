// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {ICrossMatchingAdapter} from "src/interfaces/ICrossMatchingAdapter.sol";
import {OrderIntent} from "lib/ctf-exchange/src/exchange/libraries/OrderStructs.sol";

/// @notice Test maker whose ERC-1155 receive hook re-enters the adapter's hybridMatchOrders.
/// Deploy it, then vm.etch its runtime code at a maker's EOA address (EOA signatures still verify).
contract ReentrantMaker {
    ICrossMatchingAdapter public immutable adapter;

    constructor(ICrossMatchingAdapter _adapter) {
        adapter = _adapter;
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external returns (bytes4) {
        OrderIntent memory none;
        adapter.hybridMatchOrders(
            bytes32(0), none, new ICrossMatchingAdapter.MakerOrder[](0), new uint256[](0), new uint256[](0), 0
        );
        return this.onERC1155Received.selector;
    }
}
