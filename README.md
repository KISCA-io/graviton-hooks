# Graviton V4 Hooks

Uniswap V4 hooks that protect pools from MEV extraction.

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

## Hooks

| Hook | Protection | Mechanism |
|------|-----------|-----------|
| **AntiSandwichHook** | Sandwich attacks | 99% fee on 3rd+ swap per pool per block |
| **AntiJITHook** | JIT liquidity | Blocks same-block add+remove liquidity |
| **ProgressiveFeeHook** | MEV flooding | Exponentially increasing fees per swap in block |
| **MEVRebateHook** | MEV extraction | Captures elevated fees, redistributes 50/50 to LPs and swappers |

All hooks use **transient storage** (EIP-1153, Cancun) for gas-efficient per-block state tracking.

## Install

```bash
forge install kisca-io/graviton-hooks
```

## Usage

```solidity
import {AntiSandwichHook} from "graviton-hooks/src/AntiSandwichHook.sol";

// Deploy with your PoolManager
AntiSandwichHook hook = new AntiSandwichHook(poolManager);

// Create a pool with the hook attached
poolManager.initialize(
    PoolKey({
        currency0: currency0,
        currency1: currency1,
        fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
        tickSpacing: 60,
        hooks: IHooks(address(hook))
    }),
    SQRT_PRICE_1_1
);
```

## Build & Test

```bash
forge build
forge test
```

## Requirements

- Solidity ^0.8.26
- Uniswap V4 Core
- EVM with Cancun support (transient storage)

## License

MIT
