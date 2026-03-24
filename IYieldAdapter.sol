// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface IYieldAdapter {
    function deposit(address asset, uint256 amount) external;
    function withdraw(address asset, uint256 amount, address to) external;
    //function getPriceInUsd() external view returns (uint256); // 对接预言机
    function getUnderlyingBalance(address asset, address account) external view returns (uint256);
    function getUnderlyingBalanceAndUsd(address asset, address account) external view returns (uint256, uint256);
}

