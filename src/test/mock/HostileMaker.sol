// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {ICrossMatchingAdapter} from "src/interfaces/ICrossMatchingAdapter.sol";
import {IConditionalTokens} from "src/interfaces/IConditionalTokens.sol";
import {WrappedCollateral} from "src/WrappedCollateral.sol";
import {Helpers} from "src/libraries/Helpers.sol";
import {OrderIntent} from "lib/ctf-exchange/src/exchange/libraries/OrderStructs.sol";

/// @notice Test maker whose ERC-1155 receive hook misbehaves while the adapter is settling: it unwraps some of its
/// own WCOL, merges some of its own complete sets, donates 1 USDC and 1 WCOL to the adapter, and tries to re-enter
/// hybridMatchOrders. Deploy it, then vm.etch its runtime code at a BUY maker's EOA address (EOA signatures still
/// verify). That maker must hold at least 1.5 WCOL and 0.5 complete sets of `conditionId`.
contract HostileMaker {
    address public immutable adapter;
    IERC20 public immutable usdc;
    WrappedCollateral public immutable wcol;
    IConditionalTokens public immutable ctf;
    bytes32 public immutable conditionId;

    constructor(address _adapter, IERC20 _usdc, WrappedCollateral _wcol, IConditionalTokens _ctf, bytes32 _conditionId) {
        adapter = _adapter;
        usdc = _usdc;
        wcol = _wcol;
        ctf = _ctf;
        conditionId = _conditionId;
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external returns (bytes4) {
        wcol.unwrap(address(this), 0.5e6);
        ctf.mergePositions(address(wcol), bytes32(0), conditionId, Helpers.partition(), 0.5e6);
        usdc.transfer(adapter, 1e6);
        wcol.transfer(adapter, 1e6);

        OrderIntent memory none;
        try ICrossMatchingAdapter(adapter).hybridMatchOrders(
            bytes32(0), none, new ICrossMatchingAdapter.MakerOrder[](0), new uint256[](0), new uint256[](0), 0
        ) {} catch {}
        return this.onERC1155Received.selector;
    }
}
