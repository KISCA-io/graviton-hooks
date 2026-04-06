// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {ProgressiveFeeHook} from "../src/ProgressiveFeeHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

/// @notice Tests for ProgressiveFeeHook — validates the exponential fee schedule.
/// Direct-call tests without full V4 integration.
/// TODO: Add full V4 integration tests with PoolManager and actual swap execution.
contract ProgressiveFeeHookTest is Test {
    using PoolIdLibrary for PoolKey;

    ProgressiveFeeHook hook;
    PoolKey poolKey;

    function setUp() public {
        hook = new ProgressiveFeeHook(IPoolManager(address(0xBEEF)));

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

    function _extractFee(uint24 raw) internal pure returns (uint24) {
        return raw & LPFeeLibrary.REMOVE_OVERRIDE_MASK;
    }

    function test_ComputeFee_Schedule() public view {
        // Swap 1-2: baseFee (30 bps = 3000)
        assertEq(hook.computeFee(0), 3000, "swap 1 should be base fee");
        assertEq(hook.computeFee(1), 3000, "swap 2 should be base fee");

        // Swap 3: 2x baseFee (60 bps = 6000)
        assertEq(hook.computeFee(2), 6000, "swap 3 should be 2x");

        // Swap 4: 4x baseFee (120 bps = 12000)
        assertEq(hook.computeFee(3), 12000, "swap 4 should be 4x");

        // Swap 5+: 8x baseFee (240 bps = 24000)
        assertEq(hook.computeFee(4), 24000, "swap 5 should be 8x");
        assertEq(hook.computeFee(10), 24000, "swap 11 should be 8x");
    }

    function test_FirstSwap_BaseFee() public {
        (bytes4 sel,, uint24 fee) = _callBeforeSwap();

        assertEq(sel, IHooks.beforeSwap.selector);
        uint24 actualFee = _extractFee(fee);
        assertEq(actualFee, hook.BASE_FEE(), "first swap should be base fee");
        assertTrue(fee & LPFeeLibrary.OVERRIDE_FEE_FLAG != 0, "override flag should be set");
        console2.log("Swap 1 fee (bps):", actualFee / 100);
    }

    function test_SecondSwap_BaseFee() public {
        _callBeforeSwap();
        (,, uint24 fee) = _callBeforeSwap();

        assertEq(_extractFee(fee), hook.BASE_FEE(), "second swap should be base fee");
    }

    function test_ThirdSwap_DoubleFee() public {
        _callBeforeSwap();
        _callBeforeSwap();
        (,, uint24 fee) = _callBeforeSwap();

        uint24 actualFee = _extractFee(fee);
        assertEq(actualFee, hook.BASE_FEE() * 2, "third swap should be 2x base fee");
        console2.log("Swap 3 fee (bps):", actualFee / 100);
    }

    function test_FourthSwap_QuadrupleFee() public {
        _callBeforeSwap();
        _callBeforeSwap();
        _callBeforeSwap();
        (,, uint24 fee) = _callBeforeSwap();

        assertEq(_extractFee(fee), hook.BASE_FEE() * 4, "fourth swap should be 4x base fee");
    }

    function test_FifthSwap_OctupleFee() public {
        for (uint256 i = 0; i < 4; i++) {
            _callBeforeSwap();
        }
        (,, uint24 fee) = _callBeforeSwap();

        assertEq(_extractFee(fee), hook.BASE_FEE() * 8, "fifth swap should be 8x base fee");
    }

    function test_ProgressiveFees_FullSequence() public {
        uint24[6] memory expectedBps = [uint24(30), 30, 60, 120, 240, 240];

        for (uint256 i = 0; i < 6; i++) {
            (,, uint24 fee) = _callBeforeSwap();
            uint24 actualBps = _extractFee(fee) / 100;
            assertEq(actualBps, expectedBps[i], string.concat("mismatch at swap ", vm.toString(i + 1)));
            console2.log("Swap", i + 1, "fee (bps):", actualBps);
        }
    }

    function test_NewBlock_ResetsToBaseFee() public {
        // Run up to 8x fee
        for (uint256 i = 0; i < 5; i++) {
            _callBeforeSwap();
        }

        // New block
        vm.roll(block.number + 1);

        (,, uint24 fee) = _callBeforeSwap();
        assertEq(_extractFee(fee), hook.BASE_FEE(), "new block should reset to base fee");
    }

    function test_SwapCount_Tracking() public {
        PoolId poolId = poolKey.toId();

        assertEq(hook.getSwapCount(poolId), 0);
        _callBeforeSwap();
        assertEq(hook.getSwapCount(poolId), 1);
        _callBeforeSwap();
        assertEq(hook.getSwapCount(poolId), 2);
    }

    function test_IGravitonHook_Interface() public view {
        assertEq(hook.hookName(), "GravitonProgressiveFee");
        assertEq(hook.version(), 1);
    }
}
