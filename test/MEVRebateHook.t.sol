// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {MEVRebateHook} from "../src/MEVRebateHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

/// @notice Tests for MEVRebateHook — validates MEV detection, fee escalation, and rebate logic.
/// Direct-call tests without full V4 integration.
/// TODO: Add full V4 integration tests with actual token transfers and rebate claims.
contract MEVRebateHookTest is Test {
    using PoolIdLibrary for PoolKey;

    MEVRebateHook hook;
    PoolKey poolKey;

    function setUp() public {
        hook = new MEVRebateHook(IPoolManager(address(0xBEEF)));

        poolKey = PoolKey({
            currency0: Currency.wrap(address(0x1)),
            currency1: Currency.wrap(address(0x2)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
    }

    function _swapZeroForOne() internal returns (bytes4 sel, BeforeSwapDelta delta, uint24 fee) {
        SwapParams memory params =
            SwapParams({zeroForOne: true, amountSpecified: -1e18, sqrtPriceLimitX96: uint160(1 << 96)});
        return hook.beforeSwap(address(this), poolKey, params, "");
    }

    function _swapOneForZero() internal returns (bytes4 sel, BeforeSwapDelta delta, uint24 fee) {
        SwapParams memory params =
            SwapParams({zeroForOne: false, amountSpecified: -1e18, sqrtPriceLimitX96: uint160(1 << 96)});
        return hook.beforeSwap(address(this), poolKey, params, "");
    }

    function _callAfterSwap(bool zeroForOne, int128 amount0, int128 amount1) internal returns (bytes4, int128) {
        SwapParams memory params =
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -1e18, sqrtPriceLimitX96: uint160(1 << 96)});
        BalanceDelta delta = toBalanceDelta(amount0, amount1);
        return hook.afterSwap(address(this), poolKey, params, delta, "");
    }

    function test_FirstSwap_NoMEV() public {
        (bytes4 sel,, uint24 fee) = _swapZeroForOne();

        assertEq(sel, IHooks.beforeSwap.selector);
        assertEq(fee, 0, "first swap should have no MEV fee");
    }

    function test_TwoSameDirection_NoMEV() public {
        _swapZeroForOne();
        (,, uint24 fee) = _swapZeroForOne();

        assertEq(fee, 0, "second same-direction swap should not trigger MEV");
    }

    function test_ThreeSameDirection_MEVDetected() public {
        _swapZeroForOne(); // 1st
        _swapZeroForOne(); // 2nd
        (,, uint24 fee) = _swapZeroForOne(); // 3rd — MEV threshold

        uint24 expectedFee = hook.MEV_FEE() | LPFeeLibrary.OVERRIDE_FEE_FLAG;
        assertEq(fee, expectedFee, "3rd same-direction swap should trigger MEV fee");
        console2.log("MEV fee (bps):", (fee & LPFeeLibrary.REMOVE_OVERRIDE_MASK) / 100);
    }

    function test_MixedDirections_NoMEV() public {
        _swapZeroForOne();
        _swapOneForZero();
        (,, uint24 fee) = _swapZeroForOne();

        // Only 2 zeroForOne swaps, so no MEV
        assertEq(fee, 0, "mixed directions should not trigger MEV");
    }

    function test_ThreeOneForZero_MEVDetected() public {
        _swapOneForZero();
        _swapOneForZero();
        (,, uint24 fee) = _swapOneForZero();

        assertTrue(fee != 0, "3 oneForZero should trigger MEV");
    }

    function test_BlockState_Tracking() public {
        PoolId poolId = poolKey.toId();

        _swapZeroForOne();
        _swapZeroForOne();
        _swapOneForZero();

        (uint256 total, uint256 zfo, uint256 ofz) = hook.getBlockState(poolId);
        assertEq(total, 3, "total swaps");
        assertEq(zfo, 2, "zeroForOne count");
        assertEq(ofz, 1, "oneForZero count");
    }

    function test_AfterSwap_AccumulatesRebates() public {
        PoolId poolId = poolKey.toId();

        // Trigger MEV with 3 same-direction swaps
        _swapZeroForOne();
        _swapZeroForOne();
        _swapZeroForOne();

        // Call afterSwap with a delta (simulating swap output)
        _callAfterSwap(true, -1e18, 0.99e18);

        uint256 swapperRebate = hook.swapperRebates(poolId);
        uint256 lpRebate = hook.lpRebates(poolId);

        console2.log("Swapper rebate:", swapperRebate);
        console2.log("LP rebate:", lpRebate);

        assertTrue(swapperRebate > 0, "swapper should have accumulated rebate");
        assertTrue(lpRebate > 0, "LP should have accumulated rebate");
        // 50/50 split (within rounding)
        assertApproxEqAbs(swapperRebate, lpRebate, 1, "should be ~50/50 split");
    }

    function test_AfterSwap_NoRebateBeforeMEV() public {
        PoolId poolId = poolKey.toId();

        // Only 2 swaps — no MEV
        _swapZeroForOne();
        _swapZeroForOne();

        _callAfterSwap(true, -1e18, 0.99e18);

        assertEq(hook.swapperRebates(poolId), 0, "no rebate before MEV threshold");
    }

    function test_ClaimRebate() public {
        PoolId poolId = poolKey.toId();

        // Trigger MEV
        _swapZeroForOne();
        _swapZeroForOne();
        _swapZeroForOne();
        _callAfterSwap(true, -1e18, 0.99e18);

        uint256 before = hook.swapperRebates(poolId);
        assertTrue(before > 0, "should have rebate to claim");

        hook.claimRebate(poolId);
        assertEq(hook.claimed(poolId, address(this)), before, "claimed should match available");
    }

    function test_ClaimRebate_RevertsWhenNone() public {
        PoolId poolId = poolKey.toId();

        vm.expectRevert("GravitonHook: NO_REBATE");
        hook.claimRebate(poolId);
    }

    function test_NewBlock_ResetsMEVState() public {
        _swapZeroForOne();
        _swapZeroForOne();

        vm.roll(block.number + 1);

        // New block, first swap should not trigger MEV
        (,, uint24 fee) = _swapZeroForOne();
        assertEq(fee, 0, "new block should reset MEV state");
    }

    function test_MEVDetected_Event() public {
        PoolId poolId = poolKey.toId();

        _swapZeroForOne();
        _swapZeroForOne();

        vm.expectEmit(true, false, false, true);
        emit MEVRebateHook.MEVDetected(poolId, 3, true);
        _swapZeroForOne();
    }

    function test_IGravitonHook_Interface() public view {
        assertEq(hook.hookName(), "GravitonMEVRebate");
        assertEq(hook.version(), 1);
    }
}
