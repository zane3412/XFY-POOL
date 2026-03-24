// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

contract PTToken is ERC20 {
    address public pool;
    uint256 public maturity;

    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function setPool(address _pool, uint256 _maturity) external {
        require(pool == address(0), "only");
        pool = _pool;
        maturity = _maturity;
    }

    function mint(address to, uint256 amount) external {
        require(msg.sender == pool, "no");
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        require(msg.sender == pool, "no");
        _burn(from, amount);
    }
}