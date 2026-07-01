// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./interfaces/IPriceOracle.sol";
import "./interfaces/IERC20.sol";
import "./lib/FullMath.sol";

interface IPulseXPair {
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function price0CumulativeLast() external view returns (uint256);
    function price1CumulativeLast() external view returns (uint256);
    function token0() external view returns (address);
    function token1() external view returns (address);
}

/**
 * @title  MedianOracle (Saturn v2 — hardened, mainnet-oriented)
 * @notice A manipulation-resistant price oracle for chains with no professional oracle
 *         network (like PulseChain). It prices each asset from MULTIPLE PulseX pools and
 *         takes the MEDIAN, so an attacker has to move most of the pools at once — not one.
 *         On top of the median it layers three safety mechanisms:
 *
 *           1. Liquidity floor — a pool whose asset-side reserve is below `minReserve` is
 *              ignored, so a shallow, cheap-to-manipulate pool can't poison the median.
 *           2. Min-source fail-safe — if fewer than `minSources` trustworthy pools are
 *              available, the asset is NOT re-priced; it goes stale and {getPrice} reverts,
 *              which blocks new borrows/withdrawals (but still lets repay/redeem/liquidate
 *              read the last good price). Fail closed, not open.
 *           3. Deviation rate-limit — the median can move at most `maxDeviationBps` per
 *              update. A larger jump is clamped and the asset is flagged `rateLimited`,
 *              which makes {getPrice} (used by risk-increasing actions) revert until the
 *              move settles. This caps how fast any manipulation — or a real crash — can
 *              be reflected, trading a little lag for a lot of safety.
 *
 *         Immutable: every feed and parameter is fixed in the constructor. No owner, no
 *         setter. Updates are permissionless. USD is reached in up to two hops
 *         (collateral/WPLS × WPLS/USD-stable), each hop itself a median.
 *
 *         Honest limit: no DEX oracle can safely price a token whose entire liquidity
 *         lives in one shallow pool — there is nothing to take a median of. Such tokens
 *         should not be listed as mainnet collateral.
 */
contract MedianOracle is IPriceOracle {
    using FullMath for uint256;

    uint256 private constant WAD = 1e18;
    uint256 private constant Q112 = 2 ** 112;
    uint256 private constant BPS = 10_000;

    struct Source {
        address pair;
        bool assetIsToken0;
        uint8 assetDecimals;
        uint8 quoteDecimals;
        address quoteToken;
        bool quoteIsUsd;
        uint32 windowSeconds;
        uint112 minReserve;      // liquidity floor on the asset-side reserve
        // live observation
        bool hasObservation;
        uint256 priceCumulativeLast;
        uint32 blockTimestampLast;
        uint256 lastPriceWad;    // last settled price, in QUOTE terms (WAD)
        uint256 lastSettle;      // timestamp of last settle (0 = never)
    }

    struct Asset {
        bool exists;
        uint16 minSources;
        uint16 maxDeviationBps;  // max median move accepted per update
        uint256 lastMedianWad;   // last accepted/clamped median price, USD WAD
        uint256 lastMedianTime;
        bool rateLimited;        // true when the last update had to clamp a large move
    }

    uint256 public immutable maxStaleness;
    mapping(address => Asset) public assets;
    mapping(address => Source[]) internal _sources;
    address[] public assetList;

    struct SourceConfig {
        address pair;
        address quoteToken;
        bool quoteIsUsd;
        uint32 windowSeconds;
        uint112 minReserve;
    }
    struct AssetConfig {
        address asset;
        uint16 minSources;
        uint16 maxDeviationBps;
        SourceConfig[] sources;
    }

    event MedianUpdated(address indexed asset, uint256 priceWad, uint256 sourcesUsed, bool rateLimited);

    constructor(AssetConfig[] memory configs, uint256 maxStaleness_) {
        require(maxStaleness_ > 0, "zero staleness");
        maxStaleness = maxStaleness_;

        for (uint256 i; i < configs.length; ++i) {
            AssetConfig memory c = configs[i];
            require(c.asset != address(0), "zero asset");
            require(!assets[c.asset].exists, "dup asset");
            require(c.minSources > 0 && c.sources.length >= c.minSources, "bad minSources");
            require(c.maxDeviationBps > 0 && c.maxDeviationBps <= BPS, "bad deviation");

            Asset storage a = assets[c.asset];
            a.exists = true;
            a.minSources = c.minSources;
            a.maxDeviationBps = c.maxDeviationBps;

            for (uint256 j; j < c.sources.length; ++j) {
                SourceConfig memory s = c.sources[j];
                require(s.pair != address(0) && s.quoteToken != address(0), "zero src");
                require(s.windowSeconds > 0, "window 0");
                address t0 = IPulseXPair(s.pair).token0();
                address t1 = IPulseXPair(s.pair).token1();
                bool isT0 = c.asset == t0;
                require(isT0 || c.asset == t1, "asset not in pair");
                require(s.quoteToken == (isT0 ? t1 : t0), "quote not in pair");

                _sources[c.asset].push(Source({
                    pair: s.pair,
                    assetIsToken0: isT0,
                    assetDecimals: IERC20(c.asset).decimals(),
                    quoteDecimals: IERC20(s.quoteToken).decimals(),
                    quoteToken: s.quoteToken,
                    quoteIsUsd: s.quoteIsUsd,
                    windowSeconds: s.windowSeconds,
                    minReserve: s.minReserve,
                    hasObservation: false,
                    priceCumulativeLast: 0,
                    blockTimestampLast: 0,
                    lastPriceWad: 0,
                    lastSettle: 0
                }));
            }
            assetList.push(c.asset);
        }

        // Immutable graph check: every non-USD quote must itself be a configured asset.
        uint256 n = assetList.length;
        for (uint256 i; i < n; ++i) {
            Source[] storage srcs = _sources[assetList[i]];
            for (uint256 j; j < srcs.length; ++j) {
                if (!srcs[j].quoteIsUsd) require(assets[srcs[j].quoteToken].exists, "quote asset missing");
            }
        }
    }

    // ── permissionless settle ───────────────────────────────────────────────────

    /// @notice Settle every source for `asset`, then recompute its median (subject to the
    ///         liquidity floor, min-source fail-safe and deviation rate-limit).
    function update(address asset) public {
        Asset storage a = assets[asset];
        require(a.exists, "no asset");
        Source[] storage srcs = _sources[asset];

        uint256 len = srcs.length;
        uint256[] memory prices = new uint256[](len);
        uint256 count;
        for (uint256 i; i < len; ++i) {
            (uint256 usd, bool ok) = _settleSource(srcs[i]);
            if (ok) prices[count++] = usd;
        }

        if (count < a.minSources) return; // fail-safe: freeze (price will go stale → getPrice reverts)

        uint256 med = _median(prices, count);

        if (a.lastMedianWad == 0) {
            a.lastMedianWad = med;
            a.rateLimited = false;
        } else {
            uint256 maxStep = a.lastMedianWad * a.maxDeviationBps / BPS;
            uint256 diff = med > a.lastMedianWad ? med - a.lastMedianWad : a.lastMedianWad - med;
            if (diff <= maxStep) {
                a.lastMedianWad = med;
                a.rateLimited = false;
            } else {
                // clamp the move and flag — blocks risk-increasing reads until it settles
                a.lastMedianWad = med > a.lastMedianWad ? a.lastMedianWad + maxStep : a.lastMedianWad - maxStep;
                a.rateLimited = true;
            }
        }
        a.lastMedianTime = block.timestamp;
        emit MedianUpdated(asset, a.lastMedianWad, count, a.rateLimited);
    }

    function updateAll() external {
        uint256 n = assetList.length;
        for (uint256 i; i < n; ++i) {
            try this.update(assetList[i]) {} catch {}
        }
    }

    // ── reads ────────────────────────────────────────────────────────────────────

    /// @inheritdoc IPriceOracle
    /// @dev Strict: reverts if stale, never priced, or currently rate-limited. Use for
    ///      risk-increasing actions (borrow, withdraw) so they fail closed.
    function getPrice(address asset) external view returns (uint256) {
        Asset storage a = assets[asset];
        require(a.exists && a.lastMedianTime != 0, "no price");
        require(block.timestamp - a.lastMedianTime <= maxStaleness, "stale");
        require(!a.rateLimited, "rate limited");
        return a.lastMedianWad;
    }

    /// @notice Last accepted/clamped median plus a freshness flag. Liquidations and
    ///         redemptions read this so they stay possible even when getPrice is failing closed.
    function lastGoodPrice(address asset) external view returns (uint256, bool) {
        Asset storage a = assets[asset];
        return (a.lastMedianWad, _fresh(a));
    }

    function isFresh(address asset) external view returns (bool) {
        return _fresh(assets[asset]);
    }

    function sourceCount(address asset) external view returns (uint256) { return _sources[asset].length; }
    function assetListLength() external view returns (uint256) { return assetList.length; }

    // ── internal ──────────────────────────────────────────────────────────────────

    function _fresh(Asset storage a) internal view returns (bool) {
        return a.exists && a.lastMedianTime != 0
            && block.timestamp - a.lastMedianTime <= maxStaleness && !a.rateLimited;
    }

    /// @dev Settle one source's TWAP and return its USD price (WAD) plus whether it is a
    ///      usable, sufficiently-liquid, fresh contribution to the median.
    function _settleSource(Source storage s) internal returns (uint256 usdWad, bool ok) {
        (uint112 r0, uint112 r1, uint32 tsLast) = IPulseXPair(s.pair).getReserves();
        if (r0 == 0 || r1 == 0) return (0, false);

        // liquidity floor — ignore shallow pools entirely
        uint112 assetReserve = s.assetIsToken0 ? r0 : r1;
        if (assetReserve < s.minReserve) return (0, false);

        (uint256 priceCumulative, uint32 blockTimestamp) = _currentCumulative(s.pair, s.assetIsToken0, r0, r1, tsLast);

        if (!s.hasObservation) {
            s.hasObservation = true;
            s.priceCumulativeLast = priceCumulative;
            s.blockTimestampLast = blockTimestamp;
        } else {
            uint32 elapsed;
            unchecked { elapsed = blockTimestamp - s.blockTimestampLast; }
            if (elapsed >= s.windowSeconds) {
                uint256 d;
                unchecked { d = priceCumulative - s.priceCumulativeLast; }
                uint256 twapUQ = d / elapsed;
                uint256 priceWad = twapUQ.mulDiv(WAD * (10 ** s.assetDecimals), Q112 * (10 ** s.quoteDecimals));
                if (priceWad > 0) {
                    s.lastPriceWad = priceWad;
                    s.lastSettle = block.timestamp;
                    s.priceCumulativeLast = priceCumulative;
                    s.blockTimestampLast = blockTimestamp;
                }
            }
        }

        if (s.lastSettle == 0 || block.timestamp - s.lastSettle > maxStaleness) return (0, false);

        if (s.quoteIsUsd) {
            usdWad = s.lastPriceWad;
        } else {
            // Chain through the quote's own median — but only if that hop is itself fresh,
            // so staleness/rate-limits propagate up the chain instead of being papered over
            // with a stale price. A stale hop simply drops this source from the median.
            Asset storage q = assets[s.quoteToken];
            if (!_fresh(q)) return (0, false);
            usdWad = s.lastPriceWad * q.lastMedianWad / WAD;
        }
        ok = usdWad > 0;
    }

    function _currentCumulative(address pair, bool isToken0, uint112 r0, uint112 r1, uint32 tsLast)
        internal
        view
        returns (uint256 priceCumulative, uint32 blockTimestamp)
    {
        blockTimestamp = uint32(block.timestamp % 2 ** 32);
        priceCumulative = isToken0
            ? IPulseXPair(pair).price0CumulativeLast()
            : IPulseXPair(pair).price1CumulativeLast();
        if (tsLast != blockTimestamp) {
            uint32 timeElapsed;
            unchecked { timeElapsed = blockTimestamp - tsLast; }
            unchecked {
                if (isToken0) priceCumulative += _fraction(r1, r0) * timeElapsed;
                else priceCumulative += _fraction(r0, r1) * timeElapsed;
            }
        }
    }

    function _fraction(uint112 numerator, uint112 denominator) internal pure returns (uint256) {
        return (uint256(numerator) << 112) / denominator;
    }

    /// @dev Median of the first `n` entries of `arr` (sorts in place). Even count → mean
    ///      of the two middle values.
    function _median(uint256[] memory arr, uint256 n) internal pure returns (uint256) {
        for (uint256 i = 1; i < n; ++i) {
            uint256 key = arr[i];
            uint256 j = i;
            while (j > 0 && arr[j - 1] > key) {
                arr[j] = arr[j - 1];
                --j;
            }
            arr[j] = key;
        }
        if (n % 2 == 1) return arr[n / 2];
        return (arr[n / 2 - 1] + arr[n / 2]) / 2;
    }
}
