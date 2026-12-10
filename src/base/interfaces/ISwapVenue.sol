// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

/// One atomic swap venue. The vault grants exactly `amountIn` of `tokenIn` to the
/// venue for one call and verifies the delivered balance afterwards, so an adapter
/// can never report a fill it did not make.
interface ISwapVenue {
    /// Swap `amountIn` of `tokenIn` for `tokenOut`, delivering to `recipient`.
    ///
    /// MUST be atomic and MUST revert if it cannot deliver at least `minOut`.
    /// MUST NOT keep any of the input token: the vault reconciles balances.
    function swap(
        address tokenIn,
        address tokenOut,
        uint24 fee,
        uint256 amountIn,
        uint256 minOut,
        address recipient,
        uint256 deadline
    ) external returns (uint256 amountOut);
}
