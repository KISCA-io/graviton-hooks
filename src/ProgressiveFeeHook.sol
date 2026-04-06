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

/// @title ProgressiveFeeHook
/// @notice Implements an exponentially increasing fee schedule per pool per block.
/// Early swaps in a block pay the base fee; later swaps pay progressively more,
/// discouraging MEV bots from flooding a pool with many transactions in one block.
///
/// Fee schedule (per pool per block):
///   Swap 1-2: baseFee (30 bps = 3000 hundredths of a bip)
///   Swap 3:   2x baseFee (60 bps)
///   Swap 4:   4x baseFee (120 bps)
///   Swap 5+:  8x baseFee (240 bps)
///
/// @dev Uses transient storage for per-block swap counting. Fees are capped at MAX_LP_FEE.
contract ProgressiveFeeHook is BaseTestHooks, IGravitonHook {
    using PoolIdLibrary for PoolKey;

    /// @notice The pool manager this hook is registered with
    IPoolManager public immutable poolManager;

    /// @notice Base fee in hundredths of a bip (30 bps = 3000)
    uint24 public constant BASE_FEE = 3000;

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    /// @inheritdoc IGravitonHook
    function hookName() external pure override returns (string memory) {
        return "GravitonProgressiveFee";
    }

    /// @inheritdoc IGravitonHook
    function version() external pure override returns (uint256) {
        return 1;
    }

    /// @notice Returns the current swap count for a pool in this block
    /// @param poolId The pool to query
    /// @return count The number of swaps so far in this block
    function getSwapCount(PoolId poolId) external view returns (uint256 count) {
        bytes32 slot = _swapCountSlot(poolId);
        assembly {
            count := tload(slot)
        }
    }

    /// @notice Computes the progressive fee for a given swap number (0-indexed)
    /// @param swapIndex The 0-based index of the swap in this block
    /// @return fee The fee in hundredths of a bip
    function computeFee(uint256 swapIndex) public pure returns (uint24) {
        uint24 fee;
        if (swapIndex < 2) {
            fee = BASE_FEE; // 1x
        } else if (swapIndex == 2) {
            fee = BASE_FEE * 2; // 2x
        } else if (swapIndex == 3) {
            fee = BASE_FEE * 4; // 4x
        } else {
            fee = BASE_FEE * 8; // 8x
        }

        // Cap at max LP fee (100%)
        if (fee > LPFeeLibrary.MAX_LP_FEE) {
            fee = LPFeeLibrary.MAX_LP_FEE;
        }
        return fee;
    }

    /// @notice Called before each swap. Returns progressively higher fee overrides
    /// based on how many swaps have already occurred in the current block.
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

        uint24 fee = computeFee(count);

        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @dev Computes a unique transient storage slot for the swap count of a given pool.
    function _swapCountSlot(PoolId poolId) internal view returns (bytes32) {
        return keccak256(abi.encode(poolId, block.number, "graviton.progressive.count"));
    }
}
