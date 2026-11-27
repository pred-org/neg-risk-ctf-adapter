// SPDX-License-Identifier: MIT
pragma solidity ^0.8.15;

interface IMarketCreatorAuthEE {
    error NotMarketCreator();
    error InvalidMarketCreator();

    /// @notice Emitted when an admin adds a market creator
    event NewMarketCreator(address indexed newMarketCreator, address indexed admin);

    /// @notice Emitted when an admin removes a market creator
    event RemovedMarketCreator(address indexed removedMarketCreator, address indexed admin);
}

interface IMarketCreatorAuth is IMarketCreatorAuthEE {
    function isMarketCreator(address) external view returns (bool);

    function addMarketCreator(address) external;

    function removeMarketCreator(address) external;
}
