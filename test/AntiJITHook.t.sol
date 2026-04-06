// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {AntiJITHook} from "../src/AntiJITHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

/// @notice Tests for AntiJITHook — validates same-block add+remove prevention.
/// Direct-call tests that invoke hook methods without a full V4 PoolManager.
/// TODO: Add full V4 integration tests with actual liquidity operations.
contract AntiJITHookTest is Test {
    using PoolIdLibrary for PoolKey;

    AntiJITHook hook;
    PoolKey poolKey;
    address constant LP = address(0xA11CE);

    function setUp() public {
        hook = new AntiJITHook(IPoolManager(address(0xBEEF)));

        poolKey = PoolKey({
            currency0: Currency.wrap(address(0x1)),
            currency1: Currency.wrap(address(0x2)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
    }

    function _addLiquidityParams() internal pure returns (ModifyLiquidityParams memory) {
        return ModifyLiquidityParams({tickLower: -120, tickUpper: 120, liquidityDelta: 1e18, salt: bytes32(0)});
    }

    function _removeLiquidityParams() internal pure returns (ModifyLiquidityParams memory) {
        return ModifyLiquidityParams({tickLower: -120, tickUpper: 120, liquidityDelta: -1e18, salt: bytes32(0)});
    }

    function test_AddLiquidity_RecordsBlock() public {
        PoolId poolId = poolKey.toId();

        bytes4 sel = hook.beforeAddLiquidity(LP, poolKey, _addLiquidityParams(), "");
        assertEq(sel, IHooks.beforeAddLiquidity.selector, "selector mismatch");

        uint256 addBlock = hook.getAddBlock(poolId, LP);
        assertEq(addBlock, block.number, "add block should be current block");
        console2.log("Add recorded at block:", addBlock);
    }

    function test_SameBlockRemove_Reverts() public {
        // Add liquidity
        hook.beforeAddLiquidity(LP, poolKey, _addLiquidityParams(), "");

        // Try to remove in same block — should revert (JIT pattern)
        vm.expectRevert(AntiJITHook.MinHoldPeriod.selector);
        hook.beforeRemoveLiquidity(LP, poolKey, _removeLiquidityParams(), "");
    }

    function test_NextBlockRemove_Succeeds() public {
        // Add liquidity in block N
        hook.beforeAddLiquidity(LP, poolKey, _addLiquidityParams(), "");

        // Move to block N+1
        vm.roll(block.number + 1);

        // Remove should succeed (transient storage cleared, addBlock != current block)
        bytes4 sel = hook.beforeRemoveLiquidity(LP, poolKey, _removeLiquidityParams(), "");
        assertEq(sel, IHooks.beforeRemoveLiquidity.selector, "should succeed in next block");
        console2.log("Remove succeeded in block:", block.number);
    }

    function test_RemoveWithoutAdd_Succeeds() public {
        // Remove without prior add — addBlock is 0, which != block.number (assuming block > 0)
        vm.roll(1); // ensure block.number > 0
        bytes4 sel = hook.beforeRemoveLiquidity(LP, poolKey, _removeLiquidityParams(), "");
        assertEq(sel, IHooks.beforeRemoveLiquidity.selector, "remove without add should succeed");
    }

    function test_DifferentSenders_Independent() public {
        address lp2 = address(0xB0B);

        // LP adds liquidity
        hook.beforeAddLiquidity(LP, poolKey, _addLiquidityParams(), "");

        // LP2 can still remove (they didn't add in this block)
        vm.roll(1); // ensure block > 0
        bytes4 sel = hook.beforeRemoveLiquidity(lp2, poolKey, _removeLiquidityParams(), "");
        assertEq(sel, IHooks.beforeRemoveLiquidity.selector, "different sender should be independent");
    }

    function test_DifferentPools_Independent() public {
        PoolKey memory poolKey2 = PoolKey({
            currency0: Currency.wrap(address(0x3)),
            currency1: Currency.wrap(address(0x4)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });

        // Add to pool 1
        hook.beforeAddLiquidity(LP, poolKey, _addLiquidityParams(), "");

        // Remove from pool 2 should succeed (independent tracking)
        vm.roll(1);
        bytes4 sel = hook.beforeRemoveLiquidity(LP, poolKey2, _removeLiquidityParams(), "");
        assertEq(sel, IHooks.beforeRemoveLiquidity.selector, "different pool should be independent");
    }

    function test_IGravitonHook_Interface() public view {
        assertEq(hook.hookName(), "GravitonAntiJIT");
        assertEq(hook.version(), 1);
    }
}
