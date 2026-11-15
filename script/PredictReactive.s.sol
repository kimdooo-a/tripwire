// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";

/// @notice Step 0 (read-only, run against Lasna): predicts the address the reactive
///         contract will get, so the vault on the origin chain can be told who may call it back.
/// @dev forge script script/PredictReactive.s.sol --rpc-url $LASNA_RPC
contract PredictReactive is Script {
    function run() external view {
        address deployer = vm.addr(vm.envUint("PRIVATE_KEY"));
        uint64 nonce = vm.getNonce(deployer);
        address predicted = vm.computeCreateAddress(deployer, nonce);
        console.log("DEPLOYER=%s", deployer);
        console.log("LASNA_NONCE=%s", uint256(nonce));
        console.log("REACTIVE_ADDRESS=%s", predicted);
    }
}
