// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

/// A USD price for one tokenized stock, expressed per whole token with 18 decimals.
///
/// On Base mainnet this is expected to wrap the Chainlink NAV feed. NAV is a
/// total-return series frozen outside market hours, so callers must impose a
/// staleness bound rather than assume the answer is live.
interface IPriceSource {
    /// @return priceUsd18 USD per whole token, 1e18-scaled.
    /// @return updatedAt Unix timestamp of the observation.
    function price(address token) external view returns (uint256 priceUsd18, uint256 updatedAt);
}
