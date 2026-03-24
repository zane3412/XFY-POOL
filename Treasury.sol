// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "./ProtocolTypes.sol";
import {
    AccessControlUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "../base/ReentrancyGuardUpgradeable.sol";
import {
    UUPSUpgradeable
} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {
    Initializable
} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {
    IRouterClient
} from "@chainlink/contracts-ccip/contracts/interfaces/IRouterClient.sol";
import {Client} from "@chainlink/contracts-ccip/contracts/libraries/Client.sol";
import {CCIPReceiver} from "../base/CCIPReceiver.sol";
import {
    IAny2EVMMessageReceiver
} from "@chainlink/contracts-ccip/contracts/interfaces/IAny2EVMMessageReceiver.sol";

interface IReferral {
    function bindUserReferrer(address user, address referrer) external;
    function onProtocolFeeGenerated(
        address token,
        address user, // 被邀请人
        uint256 stakeUSD, // 本次质押 USD（1e18）
        uint256 protocolFee // 本次产生的协议费（rewardToken 精度）
    ) external returns (uint256);

    function onEarlyRedemptionPenalty(
        address user,
        uint256 penaltyAmount
    ) external returns (uint256 actualReward);
}

/**
 * @title Treasury
 * @notice 协议金库：用于接收协议收入、生态合作、安全基金、应急流动性等
 * - 所有资金支出需由 owner（如多签钱包或 DAO）授权
 * - 支持任意 ERC20 资产
 */
contract Treasury is Initializable, AccessControlUpgradeable,ReentrancyGuardUpgradeable, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    address public referral;

    mapping(address => bool) public allowedAddress;

    /* ========== 事件 ========== */
    event FundReceived(
        address indexed user,
        address indexed token,
        uint256 amount,
        address sender,
        uint256 indexed tokenType
    );

    event FundWithdrawn(
        address indexed token,
        uint256 amount,
        address indexed to,
        string purpose
    );
    event EmergencyRecovered(
        address indexed token,
        uint256 amount,
        address indexed recipient
    );

    /*============角色=============*/
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    /* ========== 构造函数 ========== */
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }
    function initialize(
        address _referral,
        address _defaultAdmin
    ) public virtual initializer {
        referral = _referral;
        __AccessControl_init();
        _ReentrancyGuard_init();
        _grantRole(DEFAULT_ADMIN_ROLE, _defaultAdmin);
        _grantRole(UPGRADER_ROLE, _defaultAdmin);
        
    }

    /* ========== 接收资金 ========== */
    /// @notice 自动接收 ERC20 转账（无需主动调用）
    /// 实际上 ERC20 转账会自动到账，但可通过此函数显式记录（可选）
    receive() external payable {
        // 接收 ETH（如有需要）
    }

    function setAllowedAddress(
        address _allowedAddress,
        bool _allowed
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        allowedAddress[_allowedAddress] = _allowed;
    }

    /* ========== 资金支出（需 owner 权限） ========== */
    /**
     * @notice 提取资金用于生态合作、安全审计、流动性激励等
     * @param token 要提取的代币地址（address(0) 表示 ETH）
     * @param amount 提取数量
     * @param to 收款方地址
     * @param purpose 用途说明（链上留痕）
     */
    function withdraw(
        address token,
        uint256 amount,
        address to,
        string calldata purpose
    ) external nonReentrant onlyRole(DEFAULT_ADMIN_ROLE) {
        require(to != address(0), "Invalid recipient");
        require(bytes(purpose).length > 0, "Purpose required");

        if (token == address(0)) {
            // 提取 ETH
            require(amount <= address(this).balance, "Insufficient ETH");
            (bool success, ) = to.call{value: amount}("");
            require(success, "ETH transfer failed");
        } else {
            // 提取 ERC20
            IERC20(token).safeTransfer(to, amount);
        }

        emit FundWithdrawn(token, amount, to, purpose);
    }

    /**
     * @notice 主动存入 ERC20 到金库，并记录事件
     * @dev 调用者需先 approve 本合约
     */
    function deposit(
        address user,
        address referrer,
        address token,
        uint256 fee,
        uint256 amount,
        uint256 tokenType
    ) external nonReentrant {
        require(allowedAddress[msg.sender], "Treasury: sender not allowed");

        require(token != address(0), "Treasury: invalid token");
        require(fee > 0, "Treasury: fee must be > 0");
        IERC20(token).safeTransferFrom(msg.sender, address(this), fee);
        if (referrer != address(0)) {
            IReferral(referral).bindUserReferrer(user, referrer);
        }

        //拆分费用
        if (tokenType == ProtocolTypes.SPLIT_FEE) {
            // 记录推荐奖励 要根据referrer的等级分奖励，和返还user奖励
            uint256 shareFee = IReferral(referral).onProtocolFeeGenerated(
                token,
                user,
                amount,
                fee
            );
            if (shareFee > 0) {
                IERC20(token).safeTransfer(referral, shareFee);
            }
        } else if (tokenType == ProtocolTypes.REWARD_DISTRIBUTION) {
            // 处理奖励分发逻辑
            uint256 shareFee = IReferral(referral).onEarlyRedemptionPenalty(
                user,
                fee
            );
            if (shareFee > 0) {
                IERC20(token).safeTransfer(referral, shareFee);
            }
        }
        emit FundReceived(user, token, fee, msg.sender, tokenType);
    }

    /* ========== 查询 ========== */
    function getBalance(address token) external view returns (uint256) {
        if (token == address(0)) {
            return address(this).balance;
        }
        return IERC20(token).balanceOf(address(this));
    }


    function _authorizeUpgrade(
        address newImplementation
    ) internal virtual override onlyRole(UPGRADER_ROLE) {}
}
