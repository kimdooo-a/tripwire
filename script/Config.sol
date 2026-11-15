// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice Network constants from https://dev.reactive.network/origins-and-destinations
library Config {
    uint256 internal constant LASNA_CHAIN_ID = 5318007;
    uint256 internal constant BASE_SEPOLIA = 84532;
    uint256 internal constant UNICHAIN_SEPOLIA = 1301;
    uint256 internal constant ETHEREUM_SEPOLIA = 11155111;

    function callbackProxy(uint256 chainId_) internal pure returns (address) {
        if (chainId_ == BASE_SEPOLIA) return 0x476F44b11F5C942c58f4c8E3d0300E5710743585;
        if (chainId_ == UNICHAIN_SEPOLIA) return 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;
        if (chainId_ == ETHEREUM_SEPOLIA) return 0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4;
        revert("Config: no callback proxy for this chain, set CALLBACK_PROXY");
    }
}
