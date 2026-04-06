// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {AntiSandwichHook} from "../src/AntiSandwichHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

/// @notice Tests for AntiSandwichHook — validates swap counting and fee escalation logic.
/// These are direct-call tests that invoke the hook contract's beforeSwap without a full
/// V4 PoolManager integration. This validates the core anti-sandwich logic in isolation.
/// TODO: Add full V4 integration tests with PoolManager, test tokens, and actual swaps.
contract AntiSandwichHookTest is Test {
    using PoolIdLibrary for PoolKey;

    AntiSandwichHook hook;
    PoolKey poolKey;

    function setUp() public {
        // Use a mock address for the pool manager since we're testing hook logic directly
        hook = new AntiSandwichHook(IPoolManager(address(0xBEEF)));

        poolKey = PoolKey({
            currency0: Currency.wrap(address(0x1)),
            currency1: Currency.wrap(address(0x2)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
    }

    function _callBeforeSwap() internal returns (bytes4 selector, BeforeSwapDelta delta, uint24 fee) {
        SwapParams memory params =
            SwapParams({zeroForOne: true, amountSpecified: -1e18, sqrtPriceLimitX96: uint160(1 << 96)});
        return hook.beforeSwap(address(this), poolKey, params, "");
    }

    function test_FirstSwap_NormalFee() public {
        (bytes4 sel,, uint24 fee) = _callBeforeSwap();

        assertEq(sel, IHooks.beforeSwap.selector, "selector mismatch");
        assertEq(fee, 0, "first swap should have no fee override");
        console2.log("Swap 1 fee override:", fee);
    }

    function test_SecondSwap_NormalFee() public {
        _callBeforeSwap(); // swap 1
        (,, uint24 fee) = _callBeforeSwap(); // swap 2

        assertEq(fee, 0, "second swap should have no fee override");
        console2.log("Swap 2 fee override:", fee);
    }

    function test_ThirdSwap_PunitiveFee() public {
        _callBeforeSwap(); // swap 1
        _callBeforeSwap(); // swap 2
        (,, uint24 fee) = _callBeforeSwap(); // swap 3 — sandwich detected

        uint24 expectedFee = hook.SANDWICH_FEE() | LPFeeLibrary.OVERRIDE_FEE_FLAG;
        assertEq(fee, expectedFee, "third swap should apply 99% punitive fee");
        console2.log("Swap 3 fee override (raw):", fee);
        console2.log("Swap 3 fee (bps):", (fee & LPFeeLibrary.REMOVE_OVERRIDE_MASK) / 100);
    }

    function test_FourthSwap_StillPunitive() public {
        _callBeforeSwap();
        _callBeforeSwap();
        _callBeforeSwap();
        (,, uint24 fee) = _callBeforeSwap(); // swap 4

        uint24 expectedFee = hook.SANDWICH_FEE() | LPFeeLibrary.OVERRIDE_FEE_FLAG;
        assertEq(fee, expectedFee, "fourth swap should also be punitive");
    }

    function test_SwapCount_Increments() public {
        PoolId poolId = poolKey.toId();

        assertEq(hook.getSwapCount(poolId), 0, "initial count should be 0");

        _callBeforeSwap();
        assertEq(hook.getSwapCount(poolId), 1, "count after 1 swap");

        _callBeforeSwap();
        assertEq(hook.getSwapCount(poolId), 2, "count after 2 swaps");

        _callBeforeSwap();
        assertEq(hook.getSwapCount(poolId), 3, "count after 3 swaps");
    }

    function test_DifferentPools_IndependentCounting() public {
        PoolKey memory poolKey2 = PoolKey({
            currency0: Currency.wrap(address(0x3)),
            currency1: Currency.wrap(address(0x4)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });

        // 3 swaps on pool 1 — should trigger penalty
        _callBeforeSwap();
        _callBeforeSwap();
        (,, uint24 fee1) = _callBeforeSwap();

        // 1 swap on pool 2 — should be normal
        SwapParams memory params =
            SwapParams({zeroForOne: true, amountSpecified: -1e18, sqrtPriceLimitX96: uint160(1 << 96)});
        (,, uint24 fee2) = hook.beforeSwap(address(this), poolKey2, params, "");

        assertTrue(fee1 != 0, "pool 1 should have penalty fee");
        assertEq(fee2, 0, "pool 2 should have normal fee");
    }

    function test_NewBlock_ResetsCount() public {
        PoolId poolId = poolKey.toId();

        // 3 swaps in block 1
        _callBeforeSwap();
        _callBeforeSwap();
        _callBeforeSwap();
        assertEq(hook.getSwapCount(poolId), 3);

        // Move to next block
        vm.roll(block.number + 1);

        // Count should be 0 in the new block (transient storage + block.number in slot)
        assertEq(hook.getSwapCount(poolId), 0, "count should reset on new block");

        // First swap in new block should be normal
        (,, uint24 fee) = _callBeforeSwap();
        assertEq(fee, 0, "first swap in new block should be normal");
    }

    function test_IGravitonHook_Interface() public view {
        assertEq(hook.hookName(), "GravitonAntiSandwich");
        assertEq(hook.version(), 1);
    }
}
