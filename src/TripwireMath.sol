// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title TripwireMath
/// @notice Shared price and quote helpers used by both sides of the loop, so the
///         reactive contract and the vault agree on what "the trigger price" means.
library TripwireMath {
    uint256 internal constant PRICE_SCALE = 1e18;

    /// @notice Price of token0 denominated in token1, scaled by 1e18.
    function spotPrice(uint256 reserve0_, uint256 reserve1_) internal pure returns (uint256) {
        if (reserve0_ == 0) return 0;
        return (reserve1_ * PRICE_SCALE) / reserve0_;
    }

    /// @notice True when `price_` crossed `trigger_` in the requested direction.
    function crossed(uint256 price_, uint256 trigger_, bool triggerBelow_) internal pure returns (bool) {
        return triggerBelow_ ? price_ <= trigger_ : price_ >= trigger_;
    }

    /// @notice Uniswap V2 quote with the 0.3% fee.
    function getAmountOut(uint256 amountIn_, uint256 reserveIn_, uint256 reserveOut_) internal pure returns (uint256) {
        if (amountIn_ == 0 || reserveIn_ == 0 || reserveOut_ == 0) return 0;
        uint256 amountInWithFee = amountIn_ * 997;
        return (amountInWithFee * reserveOut_) / (reserveIn_ * 1000 + amountInWithFee);
    }
}
