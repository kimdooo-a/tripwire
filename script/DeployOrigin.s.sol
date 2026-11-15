// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {TestToken} from "../src/mocks/TestToken.sol";
import {MiniPair} from "../src/amm/MiniPair.sol";
import {TripwireVault, IV2Pair} from "../src/TripwireVault.sol";
import {Config} from "./Config.sol";

/// @notice Step 1 (origin chain: Base Sepolia or Unichain Sepolia).
///         Deploys two test tokens, a seeded Uniswap V2 style pair (price 3,000) and the vault.
/// @dev Env: PRIVATE_KEY, REACTIVE_ADDRESS (from PredictReactive)
///      optional: CALLBACK_PROXY, VAULT_FUNDING_WEI (default 0.01 ether, pays for callbacks)
contract DeployOrigin is Script {
    struct Deployed {
        address proxy;
        address reactive;
        address weth;
        address usd;
        address pair;
        address vault;
    }

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        Deployed memory d;
        d.reactive = vm.envAddress("REACTIVE_ADDRESS");
        d.proxy = vm.envOr("CALLBACK_PROXY", address(0));
        if (d.proxy == address(0)) d.proxy = Config.callbackProxy(block.chainid);

        _deploy(pk, d);

        console.log("tWETH (token0)  %s", d.weth);
        console.log("tUSD  (token1)  %s", d.usd);
        console.log("MiniPair        %s", d.pair);
        console.log("TripwireVault   %s", d.vault);
        _write(d);
    }

    function _deploy(uint256 pk_, Deployed memory d_) internal {
        address deployer = vm.addr(pk_);
        uint256 funding = vm.envOr("VAULT_FUNDING_WEI", uint256(0.01 ether));

        // Give the lower address the "WETH" name so token0 is the volatile asset (price = USD per WETH).
        uint64 nonce = vm.getNonce(deployer);
        bool firstIsLower = vm.computeCreateAddress(deployer, nonce) < vm.computeCreateAddress(deployer, nonce + 1);

        vm.startBroadcast(pk_);
        TestToken t1 =
            new TestToken(firstIsLower ? "Tripwire Test WETH" : "Tripwire Test USD", firstIsLower ? "tWETH" : "tUSD");
        TestToken t2 =
            new TestToken(firstIsLower ? "Tripwire Test USD" : "Tripwire Test WETH", firstIsLower ? "tUSD" : "tWETH");
        MiniPair pair = new MiniPair(address(t1), address(t2));
        TestToken weth = TestToken(pair.token0());
        TestToken usd = TestToken(pair.token1());

        weth.mint(address(pair), 100e18);
        usd.mint(address(pair), 300_000e18);
        pair.sync();

        TripwireVault vault =
            new TripwireVault{value: funding}(IPayable(payable(d_.proxy)), d_.reactive, IV2Pair(address(pair)));

        weth.mint(deployer, 50e18);
        usd.mint(deployer, 200_000e18);
        vm.stopBroadcast();

        d_.weth = address(weth);
        d_.usd = address(usd);
        d_.pair = address(pair);
        d_.vault = address(vault);
    }

    function _write(Deployed memory d_) internal {
        string memory k = "origin";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "deployBlock", block.number);
        vm.serializeAddress(k, "callbackProxy", d_.proxy);
        vm.serializeAddress(k, "reactive", d_.reactive);
        vm.serializeAddress(k, "weth", d_.weth);
        vm.serializeAddress(k, "usd", d_.usd);
        vm.serializeAddress(k, "pair", d_.pair);
        string memory json = vm.serializeAddress(k, "vault", d_.vault);
        vm.writeJson(json, string.concat("./deployments/", vm.toString(block.chainid), ".json"));
    }
}
