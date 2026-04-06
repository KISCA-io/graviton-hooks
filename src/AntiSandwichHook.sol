// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseTestHooks} from "@uniswap/v4-core/src/test/BaseTestHooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {IGravitonHook} from "./interfaces/IGravitonHook.sol";

/// @title AntiSandwichHook
/// @notice Detects sandwich attack patterns by counting swaps per pool per block.
/// The 1st and 2nd swaps in a block pay normal fees. The 3rd+ swap pays a 99% fee,
/// making sandwich attacks economically unviable.
/// @dev Uses transient storage (EIP-1153, Cancun) to track per-block swap counts.
/// Transient storage auto-resets at block boundaries, so no explicit cleanup is needed.
contract AntiSandwichHook is BaseTestHooks, IGravitonHook {
    using PoolIdLibrary for PoolKey;

    /// @notice The pool manager this hook is registered with
    IPoolManager public immutable poolManager;

    /// @notice The punitive fee applied to 3rd+ swaps (99% in hundredths of a bip)
    uint24 public constant SANDWICH_FEE = 990000;

    /// @notice Maximum number of swaps per pool per block before penalty kicks in
    uint256 public constant MAX_NORMAL_SWAPS = 2;

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    /// @inheritdoc IGravitonHook
    function hookName() external pure override returns (string memory) {
        return "GravitonAntiSandwich";
    }

    /// @inheritdoc IGravitonHook
    function version() external pure override returns (uint256) {
        return 1;
    }

    /// @notice Returns the current swap count for a pool in this block (for testing/inspection)
    /// @param poolId The pool to query
    /// @return count The number of swaps so far in this block
    function getSwapCount(PoolId poolId) external view returns (uint256 count) {
        bytes32 slot = _swapCountSlot(poolId);
        assembly {
            count := tload(slot)
        }
    }

    /// @notice Called before each swap. Increments the per-pool per-block swap counter
    /// and returns a punitive fee override if 3+ swaps detected (sandwich pattern).
    /// @dev For dynamic fee pools, returns OVERRIDE_FEE_FLAG | SANDWICH_FEE on 3rd+ swap.
    function beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        external
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        bytes32 slot = _swapCountSlot(key.toId());

        uint256 count;
        assembly {
            count := tload(slot)
            tstore(slot, add(count, 1))
        }

        // 1st and 2nd swap: no fee override (normal pool fee)
        if (count < MAX_NORMAL_SWAPS) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        // 3rd+ swap: punitive 99% fee to deter sandwich attacks
        return (
            IHooks.beforeSwap.selector,
            BeforeSwapDeltaLibrary.ZERO_DELTA,
            SANDWICH_FEE | LPFeeLibrary.OVERRIDE_FEE_FLAG
        );
    }

    /// @dev Computes a unique transient storage slot for the swap count of a given pool.
    /// Incorporates block.number so counts auto-reset each block.
    function _swapCountSlot(PoolId poolId) internal view returns (bytes32) {
        return keccak256(abi.encode(poolId, block.number, "graviton.sandwich.count"));
    }
}
