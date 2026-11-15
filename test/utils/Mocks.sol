// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

/// @notice Stand-in for the Reactive system contract at 0x8888...8888.
/// @dev Etched at the system address in tests. Records subscriptions and callback requests.
contract MockSystem {
    struct Sub {
        address subscriber;
        uint256 chainId;
        address contractAddr;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    struct Request {
        address requester;
        uint256 chainId;
        address recipient;
        uint64 gasLimit;
        bytes payload;
    }

    Sub[] public subs;
    Request[] internal _requests;
    uint256 public delivered;

    receive() external payable {}

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function subscribe(uint256 c, address a, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        subs.push(Sub(msg.sender, c, a, t0, t1, t2, t3));
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory config_) external {
        _requests.push(Request(msg.sender, config_.chainId, config_.recipient, config_.gasLimit, config_.payload));
    }

    function subCount() external view returns (uint256) {
        return subs.length;
    }

    function requestCount() external view returns (uint256) {
        return _requests.length;
    }

    function request(uint256 i_) external view returns (Request memory) {
        return _requests[i_];
    }

    function markDelivered(uint256 n_) external {
        delivered = n_;
    }
}

/// @notice Stand-in for the destination-chain callback proxy.
/// @dev Mirrors the documented behaviour: the first 160 bits of the first argument are
///      overwritten with the requesting reactive contract's address before the call.
contract MockCallbackProxy {
    receive() external payable {}

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function deliver(address requester_, address recipient_, uint64 gasLimit_, bytes memory payload_)
        external
        returns (bool ok, bytes memory ret)
    {
        assembly {
            // payload layout: [len][selector(4)][arg0(32)]...; arg0 starts at payload+36
            let p := add(payload_, 36)
            mstore(p, requester_)
        }
        (ok, ret) = recipient_.call{gas: gasLimit_}(payload_);
    }
}
