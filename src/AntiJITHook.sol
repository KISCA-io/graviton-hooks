// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseTestHooks} from "@uniswap/v4-core/src/test/BaseTestHooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IGravitonHook} from "./interfaces/IGravitonHook.sol";

/// @title AntiJITHook
/// @notice Prevents Just-In-Time (JIT) liquidity attacks by enforcing a minimum hold period.
/// Liquidity added and removed in the same block is blocked, since JIT bots add liquidity
/// right before a large swap and remove it immediately after to extract fees.
/// @dev Uses transient storage to record the block number when liquidity is added.
/// If removal is attempted in the same block, the transaction reverts.
contract AntiJITHook is BaseTestHooks, IGravitonHook {
    using PoolIdLibrary for PoolKey;

    /// @notice The pool manager this hook is registered with
    IPoolManager public immutable poolManager;

    error MinHoldPeriod();

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    /// @inheritdoc IGravitonHook
    function hookName() external pure override returns (string memory) {
        return "GravitonAntiJIT";
    }

    /// @inheritdoc IGravitonHook
    function version() external pure override returns (uint256) {
        return 1;
    }

    /// @notice Returns the block number when liquidity was last added for a (pool, sender) pair
    /// @param poolId The pool to query
    /// @param sender The liquidity provider address
    /// @return blockNum The block number of the last add, or 0 if none this block
    function getAddBlock(PoolId poolId, address sender) external view returns (uint256 blockNum) {
        bytes32 slot = _addBlockSlot(poolId, sender);
        assembly {
            blockNum := tload(slot)
        }
    }

    /// @notice Records the block number when liquidity is added for (poolId, sender).
    function beforeAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata,
        bytes calldata
    ) external override returns (bytes4) {
        bytes32 slot = _addBlockSlot(key.toId(), sender);
        assembly {
            tstore(slot, number())
        }
        return IHooks.beforeAddLiquidity.selector;
    }

    /// @notice Reverts if liquidity removal is attempted in the same block as the add.
    function beforeRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata,
        bytes calldata
    ) external override returns (bytes4) {
        bytes32 slot = _addBlockSlot(key.toId(), sender);
        uint256 addBlock;
        assembly {
            addBlock := tload(slot)
        }

        // If addBlock == current block, this is same-block add+remove (JIT pattern)
        if (addBlock == block.number) {
            revert MinHoldPeriod();
        }

        return IHooks.beforeRemoveLiquidity.selector;
    }

    /// @dev Computes a unique transient storage slot for the add-block of a (pool, sender) pair.
    function _addBlockSlot(PoolId poolId, address sender) internal pure returns (bytes32) {
        return keccak256(abi.encode(poolId, sender, "graviton.jit.addblock"));
    }
}
