// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/MedianOracle.sol";
import "./mocks/MockERC20.sol";
import "./mocks/MockPulseXPair.sol";

/**
 * @notice Proves the four hardening properties of MedianOracle:
 *           1. the median ignores a single manipulated pool,
 *           2. the liquidity floor drops a shallow pool entirely,
 *           3. the min-source rule fails closed when too few pools are trustworthy,
 *           4. the deviation rate-limiter clamps a large median jump and blocks borrows.
 *
 * Setup: PLSX is priced by THREE PLSX/DAI pools (DAI = $1) at $0.000079 / $0.000080 /
 * $0.000081, so the honest median is $0.000080 = 8e13 WAD. WPLS ($0.00003) gets its own
 * pool for the two-hop chaining test.
 */
contract MedianOracleTest is Test {
    MockERC20 dai;   // $1 stable
    MockERC20 wpls;
    MockERC20 plsx;

    MockPulseXPair plsxDaiA; // 0.000079
    MockPulseXPair plsxDaiB; // 0.000080  (median)
    MockPulseXPair plsxDaiC; // 0.000081
    MockPulseXPair wplsDai;  // 0.00003
    MockPulseXPair plsxWpls; // 2.6667 WPLS  → for the two-hop test

    MedianOracle oracle; // default: PLSX over the 3 DAI pools, minSources=2, maxDev 50%, no floor

    uint32 constant WINDOW = 1800; // 30 min
    uint256 constant STALE = 2 hours;
    uint112 constant DEEP = 1_000_000e18; // PLSX-side reserve of a deep pool

    function setUp() public {
        dai  = new MockERC20("Dai", "DAI", 18);
        wpls = new MockERC20("Wrapped Pulse", "WPLS", 18);
        plsx = new MockERC20("PulseX", "PLSX", 18);

        // token0 = PLSX, token1 = DAI → pricePLSX = reserve1/reserve0
        plsxDaiA = new MockPulseXPair(address(plsx), address(dai), DEEP, uint112(79e18)); // 0.000079
        plsxDaiB = new MockPulseXPair(address(plsx), address(dai), DEEP, uint112(80e18)); // 0.000080
        plsxDaiC = new MockPulseXPair(address(plsx), address(dai), DEEP, uint112(81e18)); // 0.000081

        wplsDai  = new MockPulseXPair(address(wpls), address(dai), uint112(1_000_000e18), uint112(30e18)); // 0.00003
        plsxWpls = new MockPulseXPair(address(plsx), address(wpls), uint112(300_000e18), uint112(800_000e18)); // 2.6667

        oracle = _plsxOracle(2, 5000, 0);
    }

    // ── helpers ────────────────────────────────────────────────────────────────────

    /// Build an oracle pricing PLSX from the three PLSX/DAI pools.
    function _plsxOracle(uint16 minSources, uint16 maxDevBps, uint112 minReserve)
        internal
        returns (MedianOracle)
    {
        MedianOracle.SourceConfig[] memory srcs = new MedianOracle.SourceConfig[](3);
        srcs[0] = _src(address(plsxDaiA), address(dai), true, minReserve);
        srcs[1] = _src(address(plsxDaiB), address(dai), true, minReserve);
        srcs[2] = _src(address(plsxDaiC), address(dai), true, minReserve);

        MedianOracle.AssetConfig[] memory cfg = new MedianOracle.AssetConfig[](1);
        cfg[0] = MedianOracle.AssetConfig({
            asset: address(plsx),
            minSources: minSources,
            maxDeviationBps: maxDevBps,
            sources: srcs
        });
        return new MedianOracle(cfg, STALE);
    }

    function _src(address pair, address quote, bool usd, uint112 minReserve)
        internal
        pure
        returns (MedianOracle.SourceConfig memory)
    {
        return MedianOracle.SourceConfig({
            pair: pair,
            quoteToken: quote,
            quoteIsUsd: usd,
            windowSeconds: WINDOW,
            minReserve: minReserve
        });
    }

    /// Observe → wait a window → settle, for a single-asset PLSX oracle.
    function _settle(MedianOracle o) internal {
        o.update(address(plsx));
        vm.warp(block.timestamp + WINDOW + 1);
        o.update(address(plsx));
    }

    /// Settle again after pools have been re-priced (sources already have an observation).
    function _resettle(MedianOracle o) internal {
        vm.warp(block.timestamp + WINDOW + 1);
        o.update(address(plsx));
    }

    // ── 1. median ignores a single manipulated pool ─────────────────────────────────

    function test_medianOfThreeSources() public {
        _settle(oracle);
        assertApproxEqRel(oracle.getPrice(address(plsx)), 8e13, 1e15); // 0.1%
    }

    function test_medianResistsSinglePoolPump() public {
        _settle(oracle);
        assertApproxEqRel(oracle.getPrice(address(plsx)), 8e13, 1e15);

        // Attacker pumps ONE deep pool 10× and holds it a full window.
        plsxDaiC.setReserves(DEEP, uint112(810e18)); // 0.000081 → 0.00081
        _resettle(oracle);

        // Sorted prices ≈ {0.000079, 0.000080, 0.00081} → median still the middle.
        assertApproxEqRel(oracle.getPrice(address(plsx)), 8e13, 2e15);
        assertFalse(_rateLimited(oracle, address(plsx))); // median didn't move → no clamp
    }

    // ── 2. liquidity floor drops a shallow pool ─────────────────────────────────────

    function test_liquidityFloorExcludesThinPool() public {
        // Floor at 100k PLSX-side reserve; make poolC shallow AND wildly mispriced.
        plsxDaiC.setReserves(uint112(10_000e18), uint112(8e18)); // depth 10k < floor, price 0.0008
        MedianOracle o = _plsxOracle(2, 5000, uint112(100_000e18));
        _settle(o);

        // poolC is ignored → median is the mean of A and B = (0.000079 + 0.00008)/2 = 0.0000795
        assertApproxEqRel(o.getPrice(address(plsx)), 795e11, 1e15);
    }

    // ── 3. min-source rule fails closed ─────────────────────────────────────────────

    function test_minSourcesFailSafeBlocksPricing() public {
        // Require 3 sources, but drain poolC so only 2 are usable.
        plsxDaiC.setReserves(0, 0);
        MedianOracle o = _plsxOracle(3, 5000, 0);
        _settle(o);

        // Not enough trustworthy pools → never priced → getPrice fails closed.
        assertFalse(o.isFresh(address(plsx)));
        vm.expectRevert(bytes("no price"));
        o.getPrice(address(plsx));
    }

    function test_recoversWhenSourcesReturn() public {
        plsxDaiC.setReserves(0, 0);
        MedianOracle o = _plsxOracle(3, 5000, 0);
        _settle(o);
        vm.expectRevert(bytes("no price"));
        o.getPrice(address(plsx));

        // Pool C comes back online; now 3 sources settle and a median is produced.
        plsxDaiC.setReserves(DEEP, uint112(81e18));
        o.update(address(plsx));                 // re-observe the revived pool
        vm.warp(block.timestamp + WINDOW + 1);
        o.update(address(plsx));
        assertApproxEqRel(o.getPrice(address(plsx)), 8e13, 1e15);
    }

    // ── 4. deviation rate-limiter clamps a large jump and blocks borrows ─────────────

    function test_deviationRateLimitClampsAndBlocks() public {
        MedianOracle o = _plsxOracle(2, 2000, 0); // 20% max move per update
        _settle(o);
        assertApproxEqRel(o.getPrice(address(plsx)), 8e13, 1e15);

        // Move TWO of three pools to ~2× so the *median* itself doubles to ~1.6e14.
        plsxDaiB.setReserves(DEEP, uint112(160e18)); // 0.00016
        plsxDaiC.setReserves(DEEP, uint112(162e18)); // 0.000162
        _resettle(o);

        // The +100% jump is clamped to +20% → ~9.6e13, and the asset is flagged.
        assertTrue(_rateLimited(o, address(plsx)));
        (uint256 p, bool fresh) = o.lastGoodPrice(address(plsx));
        assertApproxEqRel(p, 96e12, 1e15); // 8e13 * 1.20
        assertFalse(fresh);                // liquidations may read it, but it's not "fresh"

        // getPrice (used by borrow/withdraw) fails closed while rate-limited.
        vm.expectRevert(bytes("rate limited"));
        o.getPrice(address(plsx));
    }

    function test_rateLimitClearsWhenMoveSettles() public {
        MedianOracle o = _plsxOracle(2, 2000, 0);
        _settle(o);

        plsxDaiB.setReserves(DEEP, uint112(160e18));
        plsxDaiC.setReserves(DEEP, uint112(162e18));
        _resettle(o); // clamps once, rate-limited

        // Hold the new (higher) prices steady; each subsequent update steps +20% until
        // it catches up, and the flag clears once the median is within band again.
        for (uint256 i; i < 12; ++i) {
            if (!_rateLimited(o, address(plsx))) break;
            _resettle(o);
        }
        assertFalse(_rateLimited(o, address(plsx)));
        // settled near the real ~0.00016 median (B and C now agree, A is the low outlier)
        assertGt(o.getPrice(address(plsx)), 12e13);
    }

    // ── two-hop USD via WPLS (chaining still works under the median) ─────────────────

    /// WPLS priced from WPLS/DAI; PLSX priced from PLSX/WPLS (a non-USD quote).
    function _twoHopOracle() internal returns (MedianOracle) {
        MedianOracle.SourceConfig[] memory w = new MedianOracle.SourceConfig[](1);
        w[0] = _src(address(wplsDai), address(dai), true, 0);
        MedianOracle.SourceConfig[] memory p = new MedianOracle.SourceConfig[](1);
        p[0] = _src(address(plsxWpls), address(wpls), false, 0);

        MedianOracle.AssetConfig[] memory cfg = new MedianOracle.AssetConfig[](2);
        cfg[0] = MedianOracle.AssetConfig({asset: address(wpls), minSources: 1, maxDeviationBps: 5000, sources: w});
        cfg[1] = MedianOracle.AssetConfig({asset: address(plsx), minSources: 1, maxDeviationBps: 5000, sources: p});
        return new MedianOracle(cfg, STALE);
    }

    function _settleTwoHop(MedianOracle o) internal {
        o.update(address(wpls));
        o.update(address(plsx));
        vm.warp(block.timestamp + WINDOW + 1);
        o.update(address(wpls)); // settle the quote first
        o.update(address(plsx)); // then the asset that chains through it
    }

    function test_twoHopUsdViaWpls() public {
        MedianOracle o = _twoHopOracle();
        _settleTwoHop(o);
        assertApproxEqRel(o.getPrice(address(wpls)), 3e13, 1e15);  // $0.00003
        assertApproxEqRel(o.getPrice(address(plsx)), 8e13, 1e15);  // 2.6667 × $0.00003
    }

    /// A collateral can't be refreshed off a stale quote: staleness propagates up the chain.
    function test_chainStalenessFromQuoteBlocksAsset() public {
        MedianOracle o = _twoHopOracle();
        _settleTwoHop(o);

        // Let everything go stale, then refresh ONLY plsx — its WPLS quote stays stale.
        vm.warp(block.timestamp + STALE + 1);
        o.update(address(plsx)); // PLSX/WPLS ratio is fresh, but the WPLS→USD hop is stale

        // The stale hop drops PLSX's only source → it can't re-price → fails closed.
        assertFalse(o.isFresh(address(plsx)));
        vm.expectRevert(bytes("stale"));
        o.getPrice(address(plsx));
    }

    // ── staleness fail-safe ──────────────────────────────────────────────────────────

    function test_stalePriceReverts() public {
        _settle(oracle);
        vm.warp(block.timestamp + STALE + 1);
        assertFalse(oracle.isFresh(address(plsx)));
        vm.expectRevert(bytes("stale"));
        oracle.getPrice(address(plsx));
    }

    function test_lastGoodPriceSurvivesStaleness() public {
        _settle(oracle);
        uint256 fresh = oracle.getPrice(address(plsx));
        vm.warp(block.timestamp + STALE + 1);
        (uint256 p, bool isF) = oracle.lastGoodPrice(address(plsx));
        assertEq(p, fresh);
        assertFalse(isF);
    }

    // ── immutable construction guards ────────────────────────────────────────────────

    function test_constructorRejectsDanglingQuote() public {
        // PLSX priced in WPLS, but no WPLS feed supplied → must not deploy.
        MedianOracle.SourceConfig[] memory p = new MedianOracle.SourceConfig[](1);
        p[0] = _src(address(plsxWpls), address(wpls), false, 0);
        MedianOracle.AssetConfig[] memory cfg = new MedianOracle.AssetConfig[](1);
        cfg[0] = MedianOracle.AssetConfig({asset: address(plsx), minSources: 1, maxDeviationBps: 5000, sources: p});
        vm.expectRevert(bytes("quote asset missing"));
        new MedianOracle(cfg, STALE);
    }

    function test_constructorRejectsMinSourcesAboveSourceCount() public {
        MedianOracle.SourceConfig[] memory srcs = new MedianOracle.SourceConfig[](3);
        srcs[0] = _src(address(plsxDaiA), address(dai), true, 0);
        srcs[1] = _src(address(plsxDaiB), address(dai), true, 0);
        srcs[2] = _src(address(plsxDaiC), address(dai), true, 0);
        MedianOracle.AssetConfig[] memory cfg = new MedianOracle.AssetConfig[](1);
        cfg[0] = MedianOracle.AssetConfig({asset: address(plsx), minSources: 4, maxDeviationBps: 5000, sources: srcs});
        vm.expectRevert(bytes("bad minSources"));
        new MedianOracle(cfg, STALE);
    }

    function test_constructorRejectsZeroDeviation() public {
        MedianOracle.SourceConfig[] memory srcs = new MedianOracle.SourceConfig[](2);
        srcs[0] = _src(address(plsxDaiA), address(dai), true, 0);
        srcs[1] = _src(address(plsxDaiB), address(dai), true, 0);
        MedianOracle.AssetConfig[] memory cfg = new MedianOracle.AssetConfig[](1);
        cfg[0] = MedianOracle.AssetConfig({asset: address(plsx), minSources: 2, maxDeviationBps: 0, sources: srcs});
        vm.expectRevert(bytes("bad deviation"));
        new MedianOracle(cfg, STALE);
    }

    function test_assetAndSourceCounts() public view {
        assertEq(oracle.assetListLength(), 1);
        assertEq(oracle.sourceCount(address(plsx)), 3);
    }

    // ── internal: read the `rateLimited` flag from the public `assets` mapping ────────

    function _rateLimited(MedianOracle o, address asset) internal view returns (bool) {
        (, , , , , bool rl) = o.assets(asset);
        return rl;
    }
}
