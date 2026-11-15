// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {TripwireMath} from "./TripwireMath.sol";
import {TripwireVault} from "./TripwireVault.sol";

/// @title TripwireReactive
/// @notice The watcher. Deployed on Reactive Network (Lasna), it subscribes to
///         1. the pair's Uniswap V2 `Sync` event, i.e. every price change, and
///         2. every event of `TripwireVault`, so it keeps a live mirror of the order book
///         without any off-chain indexer. When a `Sync` crosses an order's trigger it
///         requests an `execute` callback on the origin chain.
/// @dev Nothing here runs on a timer or a keeper. Every state change is a reaction to
///      an origin-chain log delivered by the system contract.
contract TripwireReactive is AbstractReactive {
    using TripwireMath for uint256;

    /// @dev keccak256("Sync(uint112,uint112)") — identical to Uniswap V2.
    uint256 public constant SYNC_TOPIC_0 = 0x1c411e9a96e071241c2f21f7726b17ae89e3cab4c78be50e062b03a9fffbbad1;

    uint256 public constant ORDER_PLACED_TOPIC_0 = uint256(TripwireVault.OrderPlaced.selector);
    uint256 public constant ORDER_CLOSED_TOPIC_0 = uint256(TripwireVault.OrderClosed.selector);
    uint256 public constant ORDER_SKIPPED_TOPIC_0 = uint256(TripwireVault.OrderSkipped.selector);
    uint256 public constant ORDER_EXECUTED_TOPIC_0 = uint256(TripwireVault.OrderExecuted.selector);

    /// @notice Upper bound on mirrored open orders, keeps `react` gas bounded.
    uint256 public constant MAX_ACTIVE = 64;
    /// @notice Upper bound on callbacks requested by a single price update.
    uint256 public constant MAX_TRIGGERS_PER_REACT = 8;

    struct Mirror {
        bool zeroForOne;
        bool triggerBelow;
        bool pending; // a callback was requested and has not been answered yet
        uint64 expiry;
        uint256 triggerPrice;
    }

    address public immutable owner;
    uint256 public immutable originChainId;
    address public immutable pair;
    address public immutable vault;
    uint64 public immutable callbackGasLimit;

    mapping(uint256 => Mirror) public mirrors;
    uint256[] private _active;
    mapping(uint256 => uint256) private _indexPlusOne;
    /// @notice Orders that were executed, cancelled or expired; a replayed `OrderPlaced` cannot revive them.
    mapping(uint256 => bool) public closed;

    uint256 public lastPrice;
    uint256 public lastSyncBlock;

    event OrderMirrored(uint256 indexed id, bool triggerBelow, uint256 triggerPrice);
    event OrderForgotten(uint256 indexed id);
    event MirrorFull(uint256 indexed id);
    event TriggerFired(uint256 indexed id, uint256 price, uint256 originBlock, uint256 originTxHash);
    event PendingCleared(uint256 indexed id);

    error NotOwner();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @param originChainId_ Chain id of the pair and the vault (84532 Base Sepolia, 1301 Unichain Sepolia).
    /// @param pair_ Uniswap V2 compatible pair whose `Sync` events drive the price.
    /// @param vault_ `TripwireVault` on the same chain.
    /// @param callbackGasLimit_ Gas limit for each `execute` callback.
    constructor(uint256 originChainId_, address pair_, address vault_, uint64 callbackGasLimit_) payable {
        owner = msg.sender;
        originChainId = originChainId_;
        pair = pair_;
        vault = vault_;
        callbackGasLimit = callbackGasLimit_;

        // Price feed: every reserve change of the pair.
        SYSTEM.subscribe(originChainId_, pair_, SYNC_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        // Order book: every event of the vault (placed / closed / skipped / executed).
        SYSTEM.subscribe(originChainId_, vault_, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @notice Entry point called by the Reactive system contract for each matching log.
    function react(LogRecord calldata log_) external onlySystem {
        if (log_.chainId != originChainId) return;

        if (log_.contractAddress == pair) {
            if (log_.topic0 == SYNC_TOPIC_0) _onSync(log_);
            return;
        }

        if (log_.contractAddress == vault) {
            uint256 t0 = log_.topic0;
            if (t0 == ORDER_PLACED_TOPIC_0) {
                _onPlaced(log_);
            } else if (t0 == ORDER_EXECUTED_TOPIC_0 || t0 == ORDER_CLOSED_TOPIC_0) {
                _forget(log_.topic1);
            } else if (t0 == ORDER_SKIPPED_TOPIC_0) {
                _clearPending(log_.topic1);
            }
        }
    }

    // ------------------------------------------------------------------
    // Handlers
    // ------------------------------------------------------------------

    function _onSync(LogRecord calldata log_) private {
        (uint112 r0, uint112 r1) = abi.decode(log_.data, (uint112, uint112));
        uint256 price = TripwireMath.spotPrice(r0, r1);
        lastPrice = price;
        lastSyncBlock = log_.blockNumber;

        uint256 fired;
        uint256 n = _active.length;
        for (uint256 i; i < n && fired < MAX_TRIGGERS_PER_REACT; ++i) {
            uint256 id = _active[i];
            Mirror storage m = mirrors[id];
            if (m.pending) continue;
            // Lasna's clock is wall-clock time; skip orders the vault would only refund.
            if (m.expiry != 0 && block.timestamp > m.expiry) continue;
            if (!price.crossed(m.triggerPrice, m.triggerBelow)) continue;

            m.pending = true;
            ++fired;
            _requestExecute(id, log_.blockNumber, log_.txHash);
            emit TriggerFired(id, price, log_.blockNumber, log_.txHash);
        }
    }

    function _onPlaced(LogRecord calldata log_) private {
        uint256 id = log_.topic1;
        if (_indexPlusOne[id] != 0 || closed[id]) return; // already mirrored, or already finished
        (bool zeroForOne, bool triggerBelow, uint256 triggerPrice,,, uint64 expiry) =
            abi.decode(log_.data, (bool, bool, uint256, uint256, uint256, uint64));

        if (_active.length >= MAX_ACTIVE) {
            emit MirrorFull(id);
            return;
        }

        mirrors[id] = Mirror({
            zeroForOne: zeroForOne,
            triggerBelow: triggerBelow,
            pending: false,
            expiry: expiry,
            triggerPrice: triggerPrice
        });
        _active.push(id);
        _indexPlusOne[id] = _active.length;
        emit OrderMirrored(id, triggerBelow, triggerPrice);
    }

    function _forget(uint256 id_) private {
        closed[id_] = true;
        uint256 idx = _indexPlusOne[id_];
        if (idx == 0) return;
        uint256 lastId = _active[_active.length - 1];
        _active[idx - 1] = lastId;
        _indexPlusOne[lastId] = idx;
        _active.pop();
        delete _indexPlusOne[id_];
        delete mirrors[id_];
        emit OrderForgotten(id_);
    }

    function _clearPending(uint256 id_) private {
        if (_indexPlusOne[id_] == 0) return;
        mirrors[id_].pending = false;
        emit PendingCleared(id_);
    }

    function _requestExecute(uint256 id_, uint256 originBlock_, uint256 originTxHash_) private {
        // First argument is a placeholder; the callback proxy overwrites it with this contract's address.
        bytes memory payload = abi.encodeCall(TripwireVault.execute, (address(0), id_, originBlock_, originTxHash_));
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: originChainId, recipient: vault, gasLimit: callbackGasLimit, payload: payload
            })
        );
    }

    // ------------------------------------------------------------------
    // Views and maintenance
    // ------------------------------------------------------------------

    function activeOrders() external view returns (uint256[] memory) {
        return _active;
    }

    /// @notice Re-arm an order whose callback never came back (e.g. the vault ran out of funds).
    function resetPending(uint256 id_) external onlyOwner {
        _clearPending(id_);
    }

    /// @notice Settle outstanding debt to the system contract from this contract's balance.
    function coverDebt() external onlyOwner {
        _coverDebt();
    }

    function withdraw(address payable to_, uint256 amount_) external onlyOwner {
        _pay(to_, amount_);
    }
}
