# MedianOracle — CodeHawks First Flight

A single-contract audit target: a **manipulation-resistant, fully immutable price oracle** for
chains that have no professional oracle network (like PulseChain, where there is no Chainlink or
Pyth). It is the pricing core of the Saturn stablecoin protocol, extracted here as a self-contained
First Flight.

The whole point of the design is: **how do you get a trustworthy USD price on-chain when your only
inputs are manipulable AMM pools?** Your job is to decide whether it succeeds.

## About

`MedianOracle` prices each asset from **multiple** PulseX (Uniswap-V2-fork) pools at once and takes
the **median**, so an attacker has to move most of the pools — not one. On top of the median it
layers three safety mechanisms:

1. **Liquidity floor** — a pool whose asset-side reserve is below a per-source threshold is ignored,
   so a shallow, cheap-to-manipulate pool can't poison the median.
2. **Min-source fail-safe** — if fewer than `minSources` trustworthy pools are available, the asset
   is *not* re-priced; it goes stale and `getPrice` reverts, freezing new borrows (but still letting
   liquidations read the last good price). It fails **closed**.
3. **Deviation rate-limiter** — the median may move at most `maxDeviationBps` per update; a larger
   jump is clamped and the asset is flagged `rateLimited`, which makes `getPrice` revert until the
   move settles. This caps how fast any manipulation — or a real crash — can be reflected.

Prices are settled from Uniswap-V2-style **TWAPs** (time-weighted, so a one-block spot spike barely
moves them), and USD is reached in up to two hops (e.g. `PLSX/WPLS × WPLS/USD-stable`), each hop
itself a median. Every feed and parameter is fixed in the constructor — **no owner, no setter, no
upgrade.** Updates are permissionless.

## How it's used

- **Keepers / anyone** call `update(asset)` or `updateAll()` to settle the TWAP medians. Without a
  keeper, prices go stale within `maxStaleness` and pricing fails closed.
- **Consumers** call `getPrice(asset)` (strict — reverts when stale/rate-limited, for
  risk-increasing actions) or `lastGoodPrice(asset)` (last value + freshness flag, for liquidations).

## Scope

| File | nSLOC |
| --- | --- |
| `src/MedianOracle.sol` | 232 |

Supporting (not the audit target, standard/trivial): `src/interfaces/IPriceOracle.sol`,
`src/interfaces/IERC20.sol`, `src/lib/FullMath.sol` (OpenZeppelin/Remco Bloemen 512-bit mulDiv).

- **Compiler:** `0.8.28`, `via-ir`, optimizer `runs = 1`.
- **Chain:** PulseChain (chainId 369); reads PulseX V2/V1 pairs.
- **Assumes:** well-behaved ERC-20s (no fee-on-transfer / rebasing) as priced assets and quotes.

## Roles / actors
- **Keeper** — permissionless; calls `update`/`updateAll`. No privilege.
- **Consumer contract** — reads `getPrice` / `lastGoodPrice`.
- **No admin / owner.** Nothing is settable after construction.

## Known issues / accepted design (do not report)
- **The rate-limiter lags a genuine fast crash** — conservative by choice: it freezes new borrows
  and trails reality rather than chasing a possibly-manipulated move.
- **Requires a live keeper** — absence degrades to "prices stale → getPrice reverts" (fail-safe), not
  loss of funds.
- **Cannot safely price a token whose liquidity is one shallow pool** — there is nothing to take a
  median of. Such tokens are excluded at the protocol layer, not fixed here.
- **Static-analysis false positives:** "weak PRNG" on `uint32(block.timestamp % 2**32)` (standard
  UniV2 TWAP timestamp truncation), and "timestamp comparison" on 30-min / 6-h windows where miner
  ±15 s drift is immaterial.
- **`forge build` lint warnings are expected, already reviewed:** `block-timestamp` on the staleness
  checks in `MedianOracle.sol` (same 30-min/6-h-scale non-issue as above) and `divide-before-multiply`
  in `test/mocks/MockPulseXPair.sol` — that line deliberately mirrors production Uniswap V2's own
  `_update()` cumulative-price accumulation (divide-then-multiply is how UQ112x112 TWAPs are
  actually computed on-chain), not a mock bug.

## Areas of special concern
1. Can an attacker move the **median**, or slip a manipulated pool past the **liquidity floor**?
2. Is the **two-hop USD** chaining correct, and does **staleness propagate** through a stale quote?
3. Does the **rate-limiter** clamp both directions correctly, and can it get permanently stuck?
4. **TWAP math**: UQ112x112 accumulation, decimals scaling, the `FullMath.mulDiv` bounds.

## Risk classification

| | Impact: High | Impact: Medium | Impact: Low |
| --- | --- | --- | --- |
| **Likelihood: High** | Critical | High | Medium |
| **Likelihood: Medium** | High | Medium | Low |
| **Likelihood: Low** | Medium | Low | Low |

## Getting started
```bash
forge build
forge test            # 15 tests: median resistance, liquidity floor, min-source fail-safe,
                      #            deviation clamp, two-hop, chain-staleness, construction guards
forge test -vvv --match-test test_medianResistsSinglePoolPump
```
