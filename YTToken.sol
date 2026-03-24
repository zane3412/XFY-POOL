// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

// ✅ 新增接口（也可单独放 interface 文件）
interface IStakingPool {
    function updateRewardOnTransfer(
        uint256 maturity,
        address from,
        address to,
        uint256
    ) external;
}

contract YTToken is ERC20 {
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

    // ✅ YT 可自由交易！无需 hook，奖励归属当前持有者
    function _update(
        address from,
        address to,
        uint256 value
    ) internal override {
        
        // 只在非 mint/burn 且 pool 已设置时触发
        if (pool != address(0) && from != address(0) && to != address(0)) {
            IStakingPool(pool).updateRewardOnTransfer(
                maturity,
                from,
                to,
                value
            );
        }

        super._update(from, to, value);
    }
}
