// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {TripwireReactive} from "../src/TripwireReactive.sol";
import {Config} from "./Config.sol";

/// @notice Step 2 (Reactive Lasna). Deploys the reactive contract that watches the
///         origin pair and vault, funded with lREACT for its reactive transactions.
/// @dev Env: PRIVATE_KEY, ORIGIN_CHAIN_ID, PAIR, VAULT, REACTIVE_ADDRESS (expected, from step 0)
///      optional: REACTIVE_FUNDING_WEI (default 2 ether = 2 lREACT), CALLBACK_GAS (default 600000)
contract DeployReactive is Script {
    function run() external {
        require(block.chainid == Config.LASNA_CHAIN_ID, "run this against Reactive Lasna");
        uint256 pk = vm.envUint("PRIVATE_KEY");
        uint256 originChainId = vm.envUint("ORIGIN_CHAIN_ID");
        address pair = vm.envAddress("PAIR");
        address vault = vm.envAddress("VAULT");
        address expected = vm.envAddress("REACTIVE_ADDRESS");
        uint256 funding = vm.envOr("REACTIVE_FUNDING_WEI", uint256(2 ether));
        uint64 gasLimit = uint64(vm.envOr("CALLBACK_GAS", uint256(600_000)));

        vm.startBroadcast(pk);
        TripwireReactive rc = new TripwireReactive{value: funding}(originChainId, pair, vault, gasLimit);
        vm.stopBroadcast();

        // The vault only accepts callbacks from `expected`; a mismatch would make every callback revert.
        require(address(rc) == expected, "reactive address differs from the one the vault trusts");
        console.log("TripwireReactive %s", address(rc));

        string memory k = "lasna";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "deployBlock", block.number);
        vm.serializeUint(k, "originChainId", originChainId);
        string memory json = vm.serializeAddress(k, "reactive", address(rc));
        vm.writeJson(json, "./deployments/lasna.json");
    }
}
