// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IGravitonHook
/// @notice Common interface for all Graviton MEV protection hooks
interface IGravitonHook {
    /// @notice Returns the human-readable name of this hook
    /// @return The hook name
    function hookName() external view returns (string memory);

    /// @notice Returns the version of this hook
    /// @return The version number
    function version() external view returns (uint256);
}
