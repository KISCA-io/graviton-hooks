// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseTestHooks} from "@uniswap/v4-core/src/test/BaseTestHooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {IGravitonHook} from "./interfaces/IGravitonHook.sol";

/// @title MEVRebateHook
/// @notice Detects MEV patterns (3+ same-direction swaps in a block) and captures elevated fees.
/// Accumulated fees are split 50/50 between LPs and swappers. Swappers can claim their share
/// via `claimRebate()`.
///
/// Detection logic: tracks the count and net direction of swaps per pool per block using
/// transient storage. When 3+ swaps go in the same direction, subsequent swaps pay an
/// elevated MEV fee (50 bps vs normal).
///
/// @dev Rebate accounting uses persistent storage. Transient storage is used only for
/// per-block MEV detection state.
contract MEVRebateHook is BaseTestHooks, IGravitonHook {
    using PoolIdLibrary for PoolKey;

    /// @notice The pool manager this hook is registered with
    IPoolManager public immutable poolManager;

    /// @notice Elevated fee applied when MEV pattern is detected (50 bps = 5000 hundredths of a bip)
    uint24 public constant MEV_FEE = 5000;

    /// @notice Number of same-direction swaps required to trigger MEV detection
    uint256 public constant MEV_THRESHOLD = 3;

    /// @notice Accumulated rebates claimable by swappers, per pool
    mapping(PoolId => uint256) public swapperRebates;

    /// @notice Accumulated rebates for LPs, per pool
    mapping(PoolId => uint256) public lpRebates;

    /// @notice Total rebates claimed by each swapper per pool
    mapping(PoolId => mapping(address => uint256)) public claimed;

    /// @notice Emitted when an MEV pattern is detected in a pool
    event MEVDetected(PoolId indexed poolId, uint256 swapCount, bool direction);

    /// @notice Emitted when a swapper claims their rebate
    event RebateClaimed(PoolId indexed poolId, address indexed swapper, uint256 amount);

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    /// @inheritdoc IGravitonHook
    function hookName() external pure override returns (string memory) {
        return "GravitonMEVRebate";
    }

    /// @inheritdoc IGravitonHook
    function version() external pure override returns (uint256) {
        return 1;
    }

    /// @notice Returns the current block's MEV detection state for a pool
    /// @param poolId The pool to query
    /// @return totalSwaps Total swaps this block
    /// @return zeroForOneCount Number of zeroForOne swaps
    /// @return oneForZeroCount Number of oneForZero swaps
    function getBlockState(PoolId poolId)
        external
        view
        returns (uint256 totalSwaps, uint256 zeroForOneCount, uint256 oneForZeroCount)
    {
        bytes32 totalSlot = _totalSwapSlot(poolId);
        bytes32 zfoSlot = _zeroForOneSlot(poolId);
        bytes32 ofzSlot = _oneForZeroSlot(poolId);
        assembly {
            totalSwaps := tload(totalSlot)
            zeroForOneCount := tload(zfoSlot)
            oneForZeroCount := tload(ofzSlot)
        }
    }

    /// @notice Detects MEV patterns and applies elevated fees when detected.
    /// Tracks swap direction counts per pool per block in transient storage.
    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId poolId = key.toId();

        bytes32 totalSlot = _totalSwapSlot(poolId);
        bytes32 dirSlot = params.zeroForOne ? _zeroForOneSlot(poolId) : _oneForZeroSlot(poolId);

        uint256 total;
        uint256 dirCount;
        assembly {
            total := tload(totalSlot)
            dirCount := tload(dirSlot)
            tstore(totalSlot, add(total, 1))
            tstore(dirSlot, add(dirCount, 1))
        }

        // MEV detected: 3+ swaps in the same direction within one block
        bool isMEV = (dirCount + 1) >= MEV_THRESHOLD;

        if (isMEV) {
            emit MEVDetected(poolId, total + 1, params.zeroForOne);
            return (
                IHooks.beforeSwap.selector,
                BeforeSwapDeltaLibrary.ZERO_DELTA,
                MEV_FEE | LPFeeLibrary.OVERRIDE_FEE_FLAG
            );
        }

        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    /// @notice After each swap, if MEV was detected, record the elevated fee revenue
    /// for later rebate distribution.
    function afterSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) external override returns (bytes4, int128) {
        PoolId poolId = key.toId();

        bytes32 dirSlot = params.zeroForOne ? _zeroForOneSlot(poolId) : _oneForZeroSlot(poolId);
        uint256 dirCount;
        assembly {
            dirCount := tload(dirSlot)
        }

        // If this swap was during an MEV pattern, accumulate rebates
        if (dirCount >= MEV_THRESHOLD) {
            // Use absolute value of amount0 as proxy for swap size
            int128 amt0 = delta.amount0();
            uint256 absAmt = amt0 >= 0 ? uint256(uint128(amt0)) : uint256(uint128(-amt0));

            // Estimate MEV fee captured (MEV_FEE is in hundredths of a bip, so divide by 1e6)
            uint256 feeCapture = (absAmt * MEV_FEE) / 1000000;

            // Split 50/50
            uint256 half = feeCapture / 2;
            swapperRebates[poolId] += half;
            lpRebates[poolId] += (feeCapture - half);
        }

        return (IHooks.afterSwap.selector, 0);
    }

    /// @notice Allows a swapper to claim their share of accumulated rebates for a pool.
    /// @dev Simple pro-rata claim. In production, this would track individual contributions.
    /// @param poolId The pool to claim rebates from
    function claimRebate(PoolId poolId) external {
        uint256 available = swapperRebates[poolId];
        uint256 alreadyClaimed = claimed[poolId][msg.sender];

        // Simple model: first-come first-served claim from the pool
        uint256 claimable = available > alreadyClaimed ? available - alreadyClaimed : 0;
        require(claimable > 0, "GravitonHook: NO_REBATE");

        claimed[poolId][msg.sender] += claimable;
        emit RebateClaimed(poolId, msg.sender, claimable);

        // In a full implementation, this would transfer tokens via the PoolManager
    }

    // --- Transient storage slot helpers ---

    function _totalSwapSlot(PoolId poolId) internal view returns (bytes32) {
        return keccak256(abi.encode(poolId, block.number, "graviton.mev.total"));
    }

    function _zeroForOneSlot(PoolId poolId) internal view returns (bytes32) {
        return keccak256(abi.encode(poolId, block.number, "graviton.mev.zfo"));
    }

    function _oneForZeroSlot(PoolId poolId) internal view returns (bytes32) {
        return keccak256(abi.encode(poolId, block.number, "graviton.mev.ofz"));
    }
}
