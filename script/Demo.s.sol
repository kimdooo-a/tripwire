// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {TestToken} from "../src/mocks/TestToken.sol";
import {MiniPair} from "../src/amm/MiniPair.sol";
import {TripwireVault} from "../src/TripwireVault.sol";
import {TripwireMath} from "../src/TripwireMath.sol";

/// @notice Demo actions on the origin chain. Reads addresses from deployments/<chainId>.json.
/// @dev forge script script/Demo.s.sol --rpc-url $ORIGIN_RPC --broadcast --sig "place()"
///      forge script script/Demo.s.sol --rpc-url $ORIGIN_RPC --broadcast --sig "crash()"
///      forge script script/Demo.s.sol --rpc-url $ORIGIN_RPC --broadcast --sig "pump()"
contract Demo is Script {
    TestToken internal weth;
    TestToken internal usd;
    MiniPair internal pair;
    TripwireVault internal vault;

    function _load() internal {
        string memory json = vm.readFile(string.concat("./deployments/", vm.toString(block.chainid), ".json"));
        weth = TestToken(vm.parseJsonAddress(json, ".weth"));
        usd = TestToken(vm.parseJsonAddress(json, ".usd"));
        pair = MiniPair(vm.parseJsonAddress(json, ".pair"));
        vault = TripwireVault(payable(vm.parseJsonAddress(json, ".vault")));
    }

    /// @notice Arms a stop-loss (sell 1 tWETH if price <= 2,500, floor 2,200 tUSD)
    ///         and a take-profit (sell 1 tWETH if price >= 3,500, floor 3,300 tUSD).
    function place() external {
        _load();
        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        weth.approve(address(vault), type(uint256).max);
        uint256 sl = vault.placeOrder(true, true, 2_500e18, 1e18, 2_200e18, 0);
        uint256 tp = vault.placeOrder(true, false, 3_500e18, 1e18, 3_300e18, 0);
        vm.stopBroadcast();
        console.log("stop-loss order   #%s", sl);
        console.log("take-profit order #%s", tp);
        console.log("price now (x1e18) %s", vault.currentPrice());
    }

    /// @notice Market sell 12 tWETH: price falls from ~3,000 to ~2,390, crossing the stop-loss.
    function crash() external {
        _load();
        _swapWethIn(vm.envOr("DUMP_WETH", uint256(12e18)));
    }

    /// @notice Market buy with 70,000 tUSD: price rises above 3,500, crossing the take-profit.
    function pump() external {
        _load();
        uint256 amountIn = vm.envOr("PUMP_USD", uint256(70_000e18));
        address me = vm.addr(vm.envUint("PRIVATE_KEY"));
        (uint112 r0, uint112 r1,) = pair.getReserves();
        uint256 out = TripwireMath.getAmountOut(amountIn, r1, r0);
        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        usd.transfer(address(pair), amountIn);
        pair.swap(out, 0, me, "");
        vm.stopBroadcast();
        console.log("price now (x1e18) %s", vault.currentPrice());
    }

    function _swapWethIn(uint256 amountIn_) internal {
        address me = vm.addr(vm.envUint("PRIVATE_KEY"));
        (uint112 r0, uint112 r1,) = pair.getReserves();
        uint256 out = TripwireMath.getAmountOut(amountIn_, r0, r1);
        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        weth.transfer(address(pair), amountIn_);
        pair.swap(0, out, me, "");
        vm.stopBroadcast();
        console.log("price now (x1e18) %s", vault.currentPrice());
    }
}
