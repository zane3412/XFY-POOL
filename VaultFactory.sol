// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./PTToken.sol";
import "./YTToken.sol";

contract VaultFactory {
    function deployVaultTokens(
        string memory symbol,
        string memory matStr,
        address pool,
        uint256 maturity
    ) external returns (address pt, address yt) {
        PTToken _pt = new PTToken(
            string(abi.encodePacked("PT_", symbol, "_", matStr)),
            string(abi.encodePacked("PT", symbol, matStr))
        );
        YTToken _yt = new YTToken(
            string(abi.encodePacked("YT_", symbol, "_", matStr)),
            string(abi.encodePacked("YT", symbol, matStr))
        );
        
        _pt.setPool(pool, maturity);
        _yt.setPool(pool, maturity);
        
        return (address(_pt), address(_yt));
    }
}