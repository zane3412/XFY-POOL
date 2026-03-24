// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

library ProtocolTypes {
    enum ProtocolAction {
        DEPOSIT,
        SPLIT_FEE,
        REWARD_DISTRIBUTION,
        LIQUIDITY_REBATE,
        PARTNERSHIP,
        EMERGENCY_FUND,
        REPORT_POOL_WEIGHT,
        SEND_REWARD,
        NOTIFY_REWARD_RECEIVED,
        OTHER
    }

    // 可以在这里添加一些辅助转换函数
    function toUint(ProtocolAction action) internal pure returns (uint8) {
        return uint8(action);
    }

    uint256 public constant DEPOSIT = 1;

    uint256 public constant REPORT_POOL_WEIGHT = 2;

    uint256 public constant NOTIFY_REWARD_RECEIVED = 3;

    uint256 public constant SPLIT_FEE = 4;

    uint256 public constant REWARD_DISTRIBUTION = 5;
}