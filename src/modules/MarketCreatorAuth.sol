// SPDX-License-Identifier: MIT
pragma solidity ^0.8.15;

import {Auth} from "./Auth.sol";
import {IMarketCreatorAuth} from "./interfaces/IMarketCreatorAuth.sol";

/// @title MarketCreatorAuth
/// @notice Market creators can prepare markets and questions and nothing else. Admins add and remove them; being a
/// market creator grants no admin rights.
abstract contract MarketCreatorAuth is Auth, IMarketCreatorAuth {
    /// @notice The set of addresses authorized as market creators
    mapping(address => uint256) public marketCreators;

    modifier onlyMarketCreator() {
        if (marketCreators[msg.sender] != 1) revert NotMarketCreator();
        _;
    }

    /// @notice Adds a market creator
    /// @param creator - The address of the market creator
    function addMarketCreator(address creator) external onlyAdmin {
        if (creator == address(0)) revert InvalidMarketCreator();
        marketCreators[creator] = 1;
        emit NewMarketCreator(creator, msg.sender);
    }

    /// @notice Removes a market creator
    /// @param creator - The address of the market creator to be removed
    function removeMarketCreator(address creator) external onlyAdmin {
        marketCreators[creator] = 0;
        emit RemovedMarketCreator(creator, msg.sender);
    }

    /// @notice Checks if an address is a market creator
    /// @param addr - The address to be checked
    function isMarketCreator(address addr) external view returns (bool) {
        return marketCreators[addr] == 1;
    }
}
