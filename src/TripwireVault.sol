// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {TripwireMath} from "./TripwireMath.sol";

interface IERC20 {
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

interface IV2Pair {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112, uint112, uint32);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @title TripwireVault
/// @notice Holds escrowed stop-loss / take-profit orders on the origin chain and
///         executes them when the Reactive Network calls back.
/// @dev Lives on the same chain as the watched pair (Base Sepolia or Unichain Sepolia).
///      Every order event is consumed by `TripwireReactive` on Reactive Lasna, which
///      keeps a mirror of the open order book and requests `execute` callbacks.
///      `execute` re-checks everything on-chain and never reverts for business
///      reasons: it emits `OrderSkipped` so the reactive side can retry later.
contract TripwireVault is AbstractCallback {
    using TripwireMath for uint256;

    enum Status {
        None,
        Open,
        Executed,
        Cancelled,
        Expired
    }

    enum CloseReason {
        Cancelled,
        Expired
    }

    enum SkipReason {
        NotOpen,
        PriceNotMet,
        Slippage
    }

    struct Order {
        address owner;
        bool zeroForOne; // true: sell token0 for token1
        bool triggerBelow; // true: fire when price <= trigger (stop-loss on token0)
        Status status;
        uint64 expiry; // unix seconds, 0 = never (timestamps, not block counts)
        uint128 amountIn;
        uint128 minAmountOut;
        uint256 triggerPrice; // token0 priced in token1, 1e18 scale
        uint256 executedBlock;
        uint256 amountOut;
    }

    IV2Pair public immutable pair;
    address public immutable token0;
    address public immutable token1;

    uint256 public nextOrderId = 1;
    uint256 private _locked = 1;
    mapping(uint256 => Order) private _orders;

    event OrderPlaced(
        uint256 indexed id,
        address indexed owner,
        bool zeroForOne,
        bool triggerBelow,
        uint256 triggerPrice,
        uint256 amountIn,
        uint256 minAmountOut,
        uint64 expiry
    );
    event OrderClosed(uint256 indexed id, CloseReason reason);
    event OrderSkipped(uint256 indexed id, SkipReason reason, uint256 price);
    event OrderExecuted(
        uint256 indexed id,
        address indexed owner,
        uint256 amountIn,
        uint256 amountOut,
        uint256 priceAtExecution,
        uint256 originBlock,
        uint256 originTxHash,
        uint256 latencyBlocks
    );

    error ZeroAmount();
    error NotOrderOwner();
    error OrderNotOpen();
    error AmountTooLarge();
    error TransferFailed_();
    error Reentrancy();

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrancy();
        _locked = 2;
        _;
        _locked = 1;
    }

    /// @param callbackProxy_ Reactive callback proxy on this chain.
    /// @param reactive_ Address of the `TripwireReactive` contract on Reactive Network.
    /// @param pair_ Uniswap V2 compatible pair to trade against.
    constructor(IPayable callbackProxy_, address reactive_, IV2Pair pair_)
        payable
        AbstractCallback(callbackProxy_, reactive_)
    {
        pair = pair_;
        token0 = pair_.token0();
        token1 = pair_.token1();
    }

    // ------------------------------------------------------------------
    // User actions
    // ------------------------------------------------------------------

    /// @notice Escrow `amountIn_` and arm an order.
    /// @param zeroForOne_ true to sell token0 for token1, false to sell token1 for token0.
    /// @param triggerBelow_ true to fire when price(token0 in token1) <= trigger, false for >=.
    /// @param triggerPrice_ Trigger price, token0 priced in token1, scaled by 1e18.
    /// @param amountIn_ Amount of the input token to sell.
    /// @param minAmountOut_ Absolute floor on what the swap must return.
    /// @param expiry_ Unix timestamp after which the order is refunded instead of filled (0 = none).
    function placeOrder(
        bool zeroForOne_,
        bool triggerBelow_,
        uint256 triggerPrice_,
        uint256 amountIn_,
        uint256 minAmountOut_,
        uint64 expiry_
    ) external nonReentrant returns (uint256 id) {
        if (amountIn_ == 0 || triggerPrice_ == 0) revert ZeroAmount();
        if (amountIn_ > type(uint128).max || minAmountOut_ > type(uint128).max) revert AmountTooLarge();

        id = nextOrderId++;
        _orders[id] = Order({
            owner: msg.sender,
            zeroForOne: zeroForOne_,
            triggerBelow: triggerBelow_,
            status: Status.Open,
            expiry: expiry_,
            amountIn: uint128(amountIn_),
            minAmountOut: uint128(minAmountOut_),
            triggerPrice: triggerPrice_,
            executedBlock: 0,
            amountOut: 0
        });

        _pull(zeroForOne_ ? token0 : token1, msg.sender, amountIn_);
        emit OrderPlaced(id, msg.sender, zeroForOne_, triggerBelow_, triggerPrice_, amountIn_, minAmountOut_, expiry_);
    }

    /// @notice Cancel an open order and get the escrow back.
    function cancelOrder(uint256 id_) external nonReentrant {
        Order storage o = _orders[id_];
        if (o.owner != msg.sender) revert NotOrderOwner();
        if (o.status != Status.Open) revert OrderNotOpen();
        o.status = Status.Cancelled;
        emit OrderClosed(id_, CloseReason.Cancelled);
        _push(o.zeroForOne ? token0 : token1, o.owner, o.amountIn);
    }

    // ------------------------------------------------------------------
    // Reactive callback
    // ------------------------------------------------------------------

    /// @notice Called by the Reactive callback proxy when the reactive contract saw the trigger.
    /// @param rvmId_ Overwritten by the proxy with the requesting reactive contract's address.
    /// @param id_ Order id.
    /// @param originBlock_ Block number of the `Sync` log that crossed the trigger.
    /// @param originTxHash_ Transaction hash of that log, for end-to-end tracing.
    function execute(address rvmId_, uint256 id_, uint256 originBlock_, uint256 originTxHash_)
        external
        nonReentrant
        onlyServiceProvider
        onlyCallbackSender(rvmId_)
    {
        Order storage o = _orders[id_];
        (uint112 r0, uint112 r1,) = pair.getReserves();
        uint256 price = TripwireMath.spotPrice(r0, r1);

        if (o.status != Status.Open) {
            emit OrderSkipped(id_, SkipReason.NotOpen, price);
            return;
        }

        if (o.expiry != 0 && block.timestamp > o.expiry) {
            o.status = Status.Expired;
            emit OrderClosed(id_, CloseReason.Expired);
            _push(o.zeroForOne ? token0 : token1, o.owner, o.amountIn);
            return;
        }

        // Re-check the trigger against the live reserves: a callback is a request, not an order.
        if (!price.crossed(o.triggerPrice, o.triggerBelow)) {
            emit OrderSkipped(id_, SkipReason.PriceNotMet, price);
            return;
        }

        uint256 amountIn = o.amountIn;
        uint256 amountOut =
            o.zeroForOne ? TripwireMath.getAmountOut(amountIn, r0, r1) : TripwireMath.getAmountOut(amountIn, r1, r0);
        if (amountOut == 0 || amountOut < o.minAmountOut) {
            emit OrderSkipped(id_, SkipReason.Slippage, price);
            return;
        }

        // Effects before interactions.
        o.status = Status.Executed;
        o.executedBlock = block.number;
        o.amountOut = amountOut;
        uint256 latency = block.number >= originBlock_ ? block.number - originBlock_ : 0;
        emit OrderExecuted(id_, o.owner, amountIn, amountOut, price, originBlock_, originTxHash_, latency);

        _push(o.zeroForOne ? token0 : token1, address(pair), amountIn);
        if (o.zeroForOne) {
            pair.swap(0, amountOut, o.owner, "");
        } else {
            pair.swap(amountOut, 0, o.owner, "");
        }
    }

    /// @notice Settle any outstanding callback debt from this contract's balance.
    function coverDebt() external {
        _coverDebt();
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    function getOrder(uint256 id_) external view returns (Order memory) {
        return _orders[id_];
    }

    function currentPrice() external view returns (uint256) {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        return TripwireMath.spotPrice(r0, r1);
    }

    // ------------------------------------------------------------------
    // Internal
    // ------------------------------------------------------------------

    function _pull(address token_, address from_, uint256 amount_) private {
        if (!IERC20(token_).transferFrom(from_, address(this), amount_)) revert TransferFailed_();
    }

    function _push(address token_, address to_, uint256 amount_) private {
        if (!IERC20(token_).transfer(to_, amount_)) revert TransferFailed_();
    }
}
