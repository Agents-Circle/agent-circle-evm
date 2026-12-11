// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import { IPriceSource } from "../interfaces/IPriceSource.sol";

/// Test-oracle stand-in for the demo. Never deploy this on a network where real
/// money is at stake: whoever holds `owner` can set the price.
contract MockPriceSource is IPriceSource {
    address public owner;
    uint256 public priceUsd18;
    uint256 public updatedAt;

    modifier onlyOwner() {
        require(msg.sender == owner, "owner");
        _;
    }

    constructor(uint256 priceUsd18_) {
        owner = msg.sender;
        priceUsd18 = priceUsd18_;
        updatedAt = block.timestamp;
    }

    function setPrice(uint256 priceUsd18_) external onlyOwner {
        priceUsd18 = priceUsd18_;
        updatedAt = block.timestamp;
    }

    function setStale(uint256 priceUsd18_, uint256 updatedAt_) external onlyOwner {
        priceUsd18 = priceUsd18_;
        updatedAt = updatedAt_;
    }

    function price(address) external view returns (uint256, uint256) {
        return (priceUsd18, updatedAt);
    }
}
