// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, Vm} from "forge-std/Test.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";

import {TestToken} from "../src/mocks/TestToken.sol";
import {MiniPair} from "../src/amm/MiniPair.sol";
import {TripwireMath} from "../src/TripwireMath.sol";
import {TripwireVault, IV2Pair} from "../src/TripwireVault.sol";
import {TripwireReactive} from "../src/TripwireReactive.sol";
import {MockSystem, MockCallbackProxy} from "./utils/Mocks.sol";

/// @notice End-to-end loop tests without a fork:
///         origin logs -> TripwireReactive.react (as the system contract)
///         -> recorded callback request -> callback proxy -> TripwireVault.execute.
contract TripwireTest is Test {
    address payable internal constant SYSTEM = payable(0x8888888888888888888888888888888888888888);
    uint256 internal constant REACTIVE_IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    uint64 internal constant CB_GAS = 1_000_000;

    MockSystem internal sys;
    MockCallbackProxy internal proxy;
    TestToken internal base; // token0
    TestToken internal quote; // token1
    MiniPair internal pair;
    TripwireVault internal vault;
    TripwireReactive internal rc;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal whale = makeAddr("whale");

    uint256 internal processedRequests;
    uint256 internal fakeTx;

    function setUp() public {
        vm.etch(SYSTEM, address(new MockSystem()).code);
        sys = MockSystem(SYSTEM);
        proxy = new MockCallbackProxy();

        TestToken a = new TestToken("Test WETH", "tWETH");
        TestToken b = new TestToken("Test USD", "tUSD");
        pair = new MiniPair(address(a), address(b));
        base = TestToken(pair.token0());
        quote = TestToken(pair.token1());

        // Seed 100 base : 300,000 quote -> price 3,000.
        base.mint(address(pair), 100e18);
        quote.mint(address(pair), 300_000e18);
        pair.sync();

        // Same address prediction the deploy script uses: the vault must know the reactive address.
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        vault = new TripwireVault{value: 1 ether}(IPayable(payable(address(proxy))), predicted, IV2Pair(address(pair)));
        rc = new TripwireReactive{value: 1 ether}(block.chainid, address(pair), address(vault), CB_GAS);
        assertEq(address(rc), predicted, "reactive address prediction");

        base.mint(alice, 10e18);
        quote.mint(alice, 50_000e18);
        base.mint(bob, 10e18);
        vm.prank(alice);
        base.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        quote.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        base.approve(address(vault), type(uint256).max);

        vm.recordLogs();
    }

    // ------------------------------------------------------------------
    // Harness
    // ------------------------------------------------------------------

    /// @dev Feeds every recorded pair/vault log to the reactive contract and delivers every
    ///      requested callback, until the loop goes quiet. Returns callbacks delivered.
    function _relay() internal returns (uint256 delivered) {
        for (uint256 round; round < 16; ++round) {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            uint256 fed;
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].emitter != address(pair) && logs[i].emitter != address(vault)) continue;
                IReactive.LogRecord memory rec = _toRecord(logs[i]);
                vm.prank(SYSTEM);
                rc.react(rec);
                ++fed;
            }

            uint256 n = sys.requestCount();
            if (fed == 0 && n == processedRequests) return delivered;

            for (uint256 i = processedRequests; i < n; ++i) {
                MockSystem.Request memory req = sys.request(i);
                assertEq(req.requester, address(rc));
                assertEq(req.chainId, block.chainid);
                assertEq(req.recipient, address(vault));
                vm.roll(block.number + 1); // the callback lands in a later block
                (bool ok,) = proxy.deliver(req.requester, req.recipient, req.gasLimit, req.payload);
                assertTrue(ok, "callback reverted");
                ++delivered;
            }
            processedRequests = n;
        }
        revert("relay did not settle");
    }

    function _toRecord(Vm.Log memory l_) internal returns (IReactive.LogRecord memory r) {
        r.chainId = block.chainid;
        r.contractAddress = l_.emitter;
        uint256 t = l_.topics.length;
        if (t > 0) r.topic0 = uint256(l_.topics[0]);
        if (t > 1) r.topic1 = uint256(l_.topics[1]);
        if (t > 2) r.topic2 = uint256(l_.topics[2]);
        if (t > 3) r.topic3 = uint256(l_.topics[3]);
        r.data = l_.data;
        r.blockNumber = block.number;
        r.opCode = t;
        r.txHash = uint256(keccak256(abi.encode("tx", ++fakeTx)));
    }

    function _sellBase(uint256 amountIn_) internal {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        uint256 out = TripwireMath.getAmountOut(amountIn_, r0, r1);
        base.mint(whale, amountIn_);
        vm.startPrank(whale);
        base.transfer(address(pair), amountIn_);
        pair.swap(0, out, whale, "");
        vm.stopPrank();
    }

    function _sellQuote(uint256 amountIn_) internal {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        uint256 out = TripwireMath.getAmountOut(amountIn_, r1, r0);
        quote.mint(whale, amountIn_);
        vm.startPrank(whale);
        quote.transfer(address(pair), amountIn_);
        pair.swap(out, 0, whale, "");
        vm.stopPrank();
    }

    function _stopLoss(address who_, uint256 trigger_, uint256 amount_, uint256 minOut_) internal returns (uint256 id) {
        vm.prank(who_);
        id = vault.placeOrder(true, true, trigger_, amount_, minOut_, 0);
    }

    // ------------------------------------------------------------------
    // Wiring
    // ------------------------------------------------------------------

    function test_ConstructorSubscribesToPairAndVault() public view {
        assertEq(sys.subCount(), 2);
        (address s0, uint256 c0, address a0, uint256 t00, uint256 t01,,) = sys.subs(0);
        assertEq(s0, address(rc));
        assertEq(c0, block.chainid);
        assertEq(a0, address(pair));
        assertEq(t00, rc.SYNC_TOPIC_0());
        assertEq(t01, REACTIVE_IGNORE);
        (,, address a1, uint256 t10,,,) = sys.subs(1);
        assertEq(a1, address(vault));
        assertEq(t10, REACTIVE_IGNORE);
    }

    function test_SyncTopicMatchesUniswapV2() public pure {
        assertEq(
            bytes32(uint256(0x1c411e9a96e071241c2f21f7726b17ae89e3cab4c78be50e062b03a9fffbbad1)),
            keccak256("Sync(uint112,uint112)")
        );
    }

    function test_InitialPrice() public view {
        assertEq(vault.currentPrice(), 3_000e18);
    }

    // ------------------------------------------------------------------
    // Full loop
    // ------------------------------------------------------------------

    function test_StopLossFiresThroughFullLoop() public {
        uint256 id = _stopLoss(alice, 2_500e18, 1e18, 2_000e18);
        _relay();
        uint256[] memory active = rc.activeOrders();
        assertEq(active.length, 1, "mirrored");
        assertEq(active[0], id);

        uint256 quoteBefore = quote.balanceOf(alice);
        uint256 originBlock = block.number;
        _sellBase(12e18); // price ~2,390
        assertLt(vault.currentPrice(), 2_500e18);

        uint256 delivered = _relay();
        assertEq(delivered, 1, "one callback");

        TripwireVault.Order memory o = vault.getOrder(id);
        assertEq(uint8(o.status), uint8(TripwireVault.Status.Executed));
        assertEq(o.executedBlock, originBlock + 1, "latency 1 block in harness");
        assertGt(quote.balanceOf(alice) - quoteBefore, 2_000e18);
        assertEq(quote.balanceOf(alice) - quoteBefore, o.amountOut);
        assertEq(rc.activeOrders().length, 0, "forgotten after OrderExecuted");
    }

    function test_ReplayedOrderPlacedCannotReviveFinishedOrder() public {
        _stopLoss(alice, 2_500e18, 1e18, 0);
        Vm.Log[] memory placed = vm.getRecordedLogs();
        for (uint256 i; i < placed.length; ++i) {
            IReactive.LogRecord memory rec = _toRecord(placed[i]);
            vm.prank(SYSTEM);
            rc.react(rec);
        }
        _sellBase(12e18);
        assertEq(_relay(), 1);
        assertEq(rc.activeOrders().length, 0);

        // Same OrderPlaced delivered again: ignored.
        for (uint256 i; i < placed.length; ++i) {
            IReactive.LogRecord memory rec = _toRecord(placed[i]);
            vm.prank(SYSTEM);
            rc.react(rec);
        }
        assertEq(rc.activeOrders().length, 0);
        assertTrue(rc.closed(1));
    }

    function test_NoCallbackWhilePriceHolds() public {
        _stopLoss(alice, 2_500e18, 1e18, 0);
        _sellBase(2e18); // price ~2,880
        assertEq(_relay(), 0);
        assertEq(sys.requestCount(), 0);
        assertEq(rc.activeOrders().length, 1);
    }

    function test_TakeProfitFiresAbove() public {
        vm.prank(alice);
        uint256 id = vault.placeOrder(true, false, 3_500e18, 1e18, 3_000e18, 0);
        _sellBase(1e18); // price goes down: nothing
        assertEq(_relay(), 0);

        _sellQuote(40_000e18); // price ~3,900
        assertGt(vault.currentPrice(), 3_500e18);
        assertEq(_relay(), 1);
        assertEq(uint8(vault.getOrder(id).status), uint8(TripwireVault.Status.Executed));
    }

    function test_BuyTheDipSellsQuoteForBase() public {
        // zeroForOne = false: spend 2,500 quote to buy base when price <= 2,600
        vm.prank(alice);
        uint256 id = vault.placeOrder(false, true, 2_600e18, 2_500e18, 0.9e18, 0);
        uint256 baseBefore = base.balanceOf(alice);
        _sellBase(9e18); // price ~2,520
        assertEq(_relay(), 1);
        assertEq(uint8(vault.getOrder(id).status), uint8(TripwireVault.Status.Executed));
        assertGt(base.balanceOf(alice) - baseBefore, 0.9e18);
    }

    function test_SlippageSkipsThenRearms() public {
        // Floor is too tight for the first crash: execute skips, reactive clears pending.
        uint256 id = _stopLoss(alice, 2_500e18, 1e18, 2_380e18);
        _sellBase(12e18); // price ~2,390 -> out ~2,365 < 2,380
        assertEq(_relay(), 1);
        assertEq(uint8(vault.getOrder(id).status), uint8(TripwireVault.Status.Open));
        (,, bool pending,,) = rc.mirrors(id);
        assertFalse(pending, "re-armed after OrderSkipped");

        // Price recovers a little, still below trigger: next Sync fills it above the floor.
        _sellQuote(3_200e18); // price ~2,450 -> out ~2,420
        assertLt(vault.currentPrice(), 2_500e18);
        uint256 delivered = _relay();
        assertEq(delivered, 1);
        assertEq(uint8(vault.getOrder(id).status), uint8(TripwireVault.Status.Executed));
    }

    function test_PendingDeduplicatesBurstOfSyncs() public {
        _stopLoss(alice, 2_500e18, 1e18, 0);
        _sellBase(12e18);
        _sellBase(1e18);
        _sellBase(1e18);
        // Three Syncs below trigger before any callback lands: only one request.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) && logs[i].emitter != address(vault)) continue;
            IReactive.LogRecord memory rec = _toRecord(logs[i]);
            vm.prank(SYSTEM);
            rc.react(rec);
        }
        assertEq(sys.requestCount(), 1);
    }

    function test_CancelledOrderIsForgottenAndNeverFires() public {
        uint256 id = _stopLoss(alice, 2_500e18, 1e18, 0);
        _relay();
        uint256 before = base.balanceOf(alice);
        vm.prank(alice);
        vault.cancelOrder(id);
        assertEq(base.balanceOf(alice), before + 1e18, "refund");
        _relay();
        assertEq(rc.activeOrders().length, 0);

        _sellBase(12e18);
        assertEq(_relay(), 0);
    }

    function test_ExpiredOrderIsNotTriggered() public {
        vm.prank(alice);
        vault.placeOrder(true, true, 2_500e18, 1e18, 0, uint64(block.timestamp + 60));
        _relay();
        vm.warp(block.timestamp + 61);
        _sellBase(12e18);
        assertEq(_relay(), 0);
    }

    function test_VaultRefundsIfCallbackArrivesAfterExpiry() public {
        vm.prank(alice);
        uint256 id = vault.placeOrder(true, true, 2_500e18, 1e18, 0, uint64(block.timestamp + 60));
        uint256 before = base.balanceOf(alice);
        vm.warp(block.timestamp + 61);
        vm.prank(address(proxy));
        vault.execute(address(rc), id, block.number, 0);
        assertEq(uint8(vault.getOrder(id).status), uint8(TripwireVault.Status.Expired));
        assertEq(base.balanceOf(alice), before + 1e18);
    }

    function test_TriggerCapPerReact() public {
        for (uint256 i; i < 10; ++i) {
            _stopLoss(i % 2 == 0 ? alice : bob, 2_500e18, 0.5e18, 0);
        }
        _relay();
        assertEq(rc.activeOrders().length, 10);

        _sellBase(12e18);
        // First Sync fires 8; the fills emit Syncs that fire the remaining 2.
        assertEq(_relay(), 10);
        assertEq(rc.activeOrders().length, 0);
    }

    // ------------------------------------------------------------------
    // Access control
    // ------------------------------------------------------------------

    function test_ReactOnlyFromSystem() public {
        IReactive.LogRecord memory rec;
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM));
        rc.react(rec);
    }

    function test_ExecuteOnlyFromProxy() public {
        uint256 id = _stopLoss(alice, 2_500e18, 1e18, 0);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), address(proxy)));
        vault.execute(address(rc), id, 0, 0);
    }

    function test_ExecuteRejectsForeignReactiveContract() public {
        uint256 id = _stopLoss(alice, 2_500e18, 1e18, 0);
        address impostor = makeAddr("impostor");
        vm.prank(address(proxy));
        vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, impostor, address(rc)));
        vault.execute(impostor, id, 0, 0);
    }

    function test_ExecuteRechecksPriceOnChain() public {
        uint256 id = _stopLoss(alice, 2_500e18, 1e18, 0);
        vm.recordLogs();
        vm.prank(address(proxy));
        vault.execute(address(rc), id, block.number, 0); // price is 3,000: not met
        assertEq(uint8(vault.getOrder(id).status), uint8(TripwireVault.Status.Open));
    }

    function test_IgnoresLogsFromOtherChains() public {
        _stopLoss(alice, 2_500e18, 1e18, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(vault)) continue;
            IReactive.LogRecord memory rec = _toRecord(logs[i]);
            rec.chainId = 1;
            vm.prank(SYSTEM);
            rc.react(rec);
        }
        assertEq(rc.activeOrders().length, 0);
    }

    function test_OnlyOrderOwnerCancels() public {
        uint256 id = _stopLoss(alice, 2_500e18, 1e18, 0);
        vm.prank(bob);
        vm.expectRevert(TripwireVault.NotOrderOwner.selector);
        vault.cancelOrder(id);
    }

    function test_OwnerCanResetPending() public {
        uint256 id = _stopLoss(alice, 2_500e18, 1e18, 0);
        _relay();
        _sellBase(12e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            IReactive.LogRecord memory rec = _toRecord(logs[i]);
            vm.prank(SYSTEM);
            rc.react(rec);
        }
        (,, bool pending,,) = rc.mirrors(id);
        assertTrue(pending);
        vm.prank(alice);
        vm.expectRevert(TripwireReactive.NotOwner.selector);
        rc.resetPending(id);
        rc.resetPending(id); // test contract deployed it
        (,, pending,,) = rc.mirrors(id);
        assertFalse(pending);
    }

    // ------------------------------------------------------------------
    // Fuzz
    // ------------------------------------------------------------------

    /// @dev Whatever the trigger, the vault only fills when the live price has crossed it.
    function testFuzz_FillsOnlyWhenCrossed(uint256 trigger_, uint256 dump_) public {
        trigger_ = bound(trigger_, 1_000e18, 2_990e18);
        dump_ = bound(dump_, 0.1e18, 60e18);
        uint256 id = _stopLoss(alice, trigger_, 0.1e18, 0);
        _relay();
        _sellBase(dump_);
        uint256 price = vault.currentPrice();
        _relay();
        TripwireVault.Order memory o = vault.getOrder(id);
        if (price <= trigger_) {
            assertEq(uint8(o.status), uint8(TripwireVault.Status.Executed));
        } else {
            assertEq(uint8(o.status), uint8(TripwireVault.Status.Open));
        }
    }
}
