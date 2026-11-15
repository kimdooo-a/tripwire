// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// @title MiniPair
/// @notice A minimal constant-product pair that keeps the Uniswap V2 pair surface
///         (`getReserves`, `swap`, `sync`) and emits the exact Uniswap V2 `Sync`
///         and `Swap` events. Tripwire's reactive contract listens to `Sync`, so the
///         same reactive contract works unchanged against a real Uniswap V2 pair.
/// @dev Testnet liquidity is thin, so the demo ships its own pair. No LP tokens:
///      liquidity is added by transferring tokens in and calling `sync()`.
contract MiniPair {
    address public immutable token0;
    address public immutable token1;

    uint112 private _reserve0;
    uint112 private _reserve1;
    uint32 private _blockTimestampLast;

    uint256 private _unlocked = 1;

    /// @dev Identical signature to Uniswap V2: topic0 = keccak256("Sync(uint112,uint112)").
    event Sync(uint112 reserve0, uint112 reserve1);
    event Swap(
        address indexed sender,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out,
        address indexed to
    );

    error Locked();
    error InsufficientOutputAmount();
    error InsufficientLiquidity();
    error InsufficientInputAmount();
    error InvalidTo();
    error K();
    error Overflow();

    modifier lock() {
        if (_unlocked != 1) revert Locked();
        _unlocked = 0;
        _;
        _unlocked = 1;
    }

    constructor(address tokenA_, address tokenB_) {
        (token0, token1) = tokenA_ < tokenB_ ? (tokenA_, tokenB_) : (tokenB_, tokenA_);
    }

    function getReserves() external view returns (uint112 reserve0_, uint112 reserve1_, uint32 blockTimestampLast_) {
        return (_reserve0, _reserve1, _blockTimestampLast);
    }

    /// @notice Uniswap V2 style swap: send the input token first, then call `swap`.
    function swap(uint256 amount0Out_, uint256 amount1Out_, address to_, bytes calldata) external lock {
        if (amount0Out_ == 0 && amount1Out_ == 0) revert InsufficientOutputAmount();
        (uint112 r0, uint112 r1) = (_reserve0, _reserve1);
        if (amount0Out_ >= r0 || amount1Out_ >= r1) revert InsufficientLiquidity();
        if (to_ == token0 || to_ == token1) revert InvalidTo();

        if (amount0Out_ > 0) IERC20Min(token0).transfer(to_, amount0Out_);
        if (amount1Out_ > 0) IERC20Min(token1).transfer(to_, amount1Out_);

        uint256 balance0 = IERC20Min(token0).balanceOf(address(this));
        uint256 balance1 = IERC20Min(token1).balanceOf(address(this));

        uint256 amount0In = balance0 > r0 - amount0Out_ ? balance0 - (r0 - amount0Out_) : 0;
        uint256 amount1In = balance1 > r1 - amount1Out_ ? balance1 - (r1 - amount1Out_) : 0;
        if (amount0In == 0 && amount1In == 0) revert InsufficientInputAmount();

        _checkK(balance0, balance1, amount0In, amount1In, r0, r1);
        _update(balance0, balance1);
        emit Swap(msg.sender, amount0In, amount1In, amount0Out_, amount1Out_, to_);
    }

    /// @dev 0.3% fee, same invariant check as Uniswap V2.
    function _checkK(uint256 b0_, uint256 b1_, uint256 in0_, uint256 in1_, uint112 r0_, uint112 r1_) private pure {
        uint256 adjusted0 = b0_ * 1000 - in0_ * 3;
        uint256 adjusted1 = b1_ * 1000 - in1_ * 3;
        if (adjusted0 * adjusted1 < uint256(r0_) * uint256(r1_) * 1_000_000) revert K();
    }

    /// @notice Force reserves to match balances (used to seed liquidity).
    function sync() external lock {
        _update(IERC20Min(token0).balanceOf(address(this)), IERC20Min(token1).balanceOf(address(this)));
    }

    function _update(uint256 balance0_, uint256 balance1_) private {
        if (balance0_ > type(uint112).max || balance1_ > type(uint112).max) revert Overflow();
        _reserve0 = uint112(balance0_);
        _reserve1 = uint112(balance1_);
        _blockTimestampLast = uint32(block.timestamp);
        emit Sync(_reserve0, _reserve1);
    }
}
