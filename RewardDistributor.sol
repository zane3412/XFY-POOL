// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "../base/ReentrancyGuardUpgradeable.sol";
import {
    AccessControlUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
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

/**
 * @title 奖励接收接口
 * @dev 质押池需要实现此接口以接收来自 RewardDistributor 的奖励
 */
interface IRewardCCIP {
    /**
     * @notice 接收来自 RewardDistributor 的奖励
     * @param totalReward 总奖励金额
     */
    function notifyRewardReceived(
        address poolAddress,
        uint64 chainSelector,
        uint256 totalReward
    ) external payable returns (bytes32 messageId);

    function notifyRewardReceivedFee(
        address poolAddress,
        uint64 chainSelector,
        uint256 totalReward
    ) external view returns (uint256 klFee);
}

/**
 * @title 全局奖励分配器（单笔总奖励版本）
 * @dev
 * - 每天接收固定数量奖励代币（如 1000）
 * - 质押池需主动上报自己的权重（质押量 × 锁仓时间）
 * - 按上报权重分配奖励给质押池，由质押池内部细分
 */
contract RewardDistributor is
    Initializable,
    ReentrancyGuardUpgradeable,
    AccessControlUpgradeable,
    CCIPReceiver,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;

    IERC20 public rewardToken;

    address public rewardCCIP;

    /// @notice 项目方注入的激励总剩余量（尚未释放）
    uint256 public rewardReserve;

    /// @notice 当前可用于分配的奖励余额（已释放，未分配）
    uint256 public distributableReward;

    /// @notice 每天释放量
    uint256 public dailyReleaseAmount;

    /// @notice 上一次释放的日期
    uint256 public lastReleaseDay;

    // 所有质押池
    address[] public stakingPools;
    mapping(address => uint64) public stakingPoolchainSelector;
    mapping(address => bool) public isPoolRegistered;

    uint64 public chainSelector;

    IRouterClient public routerClient;

    // 每日奖励总量（18 decimals）
    uint256 public dailyRewardAmount;

    // 上次分配的日期（以天为单位）
    uint256 public lastDistributionDay;

    // 每次分配前，质押池需上报自己的权重
    mapping(address => uint256) public poolWeights;

    mapping(uint256 => mapping(address => bool)) public hasReportedToday;
    mapping(uint256 => address[]) public reportedPoolsByDay;

    event PoolRegistered(address pool);
    event PoolWeightReported(address pool, uint256 weight);
    event DailyRewardInjected(uint256 day, uint256 totalAmount);
    event PoolRewardDistributed(
        address pool,
        uint64 chainSelector,
        uint256 amount
    );
    event RewardInjected(address indexed from, uint256 amount);
    event DailyReleaseExecuted(uint256 day, uint256 amount);
    event DailyReleaseAmountUpdated(uint256 amount);

    /*============角色=============*/
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    bytes32 public constant BACKGROUND_ROLE = keccak256("BACKGROUND_ROLE");

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _rewardToken,
        address _router,
        address _defaultAdmin
    ) public virtual initializer {
        require(_rewardToken != address(0), "not");
        rewardToken = IERC20(_rewardToken);
        routerClient = IRouterClient(_router);
        __AccessControl_init();
        __CCIPReceiver_init(_router);
        _grantRole(DEFAULT_ADMIN_ROLE, _defaultAdmin);
        _grantRole(UPGRADER_ROLE, _defaultAdmin);
        _ReentrancyGuard_init();
    }

    function setBackgroundRole(
        address backgrondAddress
    ) public onlyRole(DEFAULT_ADMIN_ROLE) {
        _grantRole(BACKGROUND_ROLE, backgrondAddress);
    }

    function setRouter(address _router) public onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_router != address(0), "not");
        routerClient = IRouterClient(_router);
    }

    function setRewardCCIP(
        address _rewardCCIP
    ) public onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_rewardCCIP != address(0), "not");
        rewardCCIP = _rewardCCIP;
    }

    function setChainSelector(
        uint64 _chainSelector
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        chainSelector = _chainSelector;
    }

    /**
     * @notice 注册质押池
     */
    function registerPool(
        address pool,
        uint64 chainSelector
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(!isPoolRegistered[pool], "yes");
        require(pool != address(0), "not");

        isPoolRegistered[pool] = true;
        stakingPools.push(pool);
        stakingPoolchainSelector[pool] = chainSelector;

        emit PoolRegistered(pool);
    }

    /**
     * @notice 设置每日奖励总量
     */
    function setDailyRewardAmount(
        uint256 amount
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        dailyRewardAmount = amount;
    }

    /**
     * @notice 质押池上报自己的权重（质押量 × 锁仓时间）
     * @dev 由质押池在合适时机调用（如每次质押/赎回后）
     */
    function reportPoolWeight(
        address poolAddress,
        uint256 weight,
        uint256 xfyAmount
    ) external {
        require(rewardCCIP == msg.sender, "not registered");
        //console.log("Pool weight reported:");
        uint256 today = block.timestamp / 1 days;
        //把代币转入合约
        rewardToken.transferFrom(msg.sender, address(this), xfyAmount);
        // 进入公共奖励池
        distributableReward += xfyAmount;
        //console.log(weight);
        poolWeights[poolAddress] = weight;

        if (!hasReportedToday[today][poolAddress]) {
            hasReportedToday[today][poolAddress] = true;
            reportedPoolsByDay[today].push(poolAddress); // 记录地址
        }

        emit PoolWeightReported(poolAddress, weight);
    }
    

    function getReportedPoolsToday() external view returns (address[] memory) {
        return reportedPoolsByDay[block.timestamp / 1 days];
    }

    /**
     * @notice 链下每天调用一次：注入并分配奖励
     * @dev 要求所有池子先上报权重，否则分配失败
     */
    function injectAndDistribute()
        external
        payable
        nonReentrant
        onlyRole(BACKGROUND_ROLE)
    {
        // 1. 先释放当天奖励
        _releaseDailyReward();

        require(distributableReward > 0, "no distributable reward");

        uint256 currentDay = block.timestamp / 1 days;
        require(currentDay > lastDistributionDay, "already distributed");

        uint256 poolCount = stakingPools.length;
        require(poolCount > 0, "no pools");

        uint256 totalWeight = 0;
        uint256[] memory weights = new uint256[](poolCount);

        for (uint256 i = 0; i < poolCount; i++) {
            weights[i] = poolWeights[stakingPools[i]];
            totalWeight += weights[i];
        }

        if (totalWeight <= 0) return;
        //require(totalWeight > 0, "no weights");

        uint256 amountToDistribute = distributableReward;
        distributableReward = 0;

        uint256 remaining = amountToDistribute;

        for (uint256 i = 0; i < poolCount; i++) {
            uint256 share = (weights[i] * amountToDistribute) / totalWeight;
            _distributeToPool(stakingPools[i], share, 0);
            remaining -= share;
        }

        _distributeToPool(stakingPools[poolCount - 1], remaining, 0);

        // 清空权重
        for (uint256 i = 0; i < poolCount; i++) {
            poolWeights[stakingPools[i]] = 0;
        }

        lastDistributionDay = currentDay;
        emit DailyRewardInjected(currentDay, amountToDistribute);
    }

    function releaseDailyReward() external onlyRole(BACKGROUND_ROLE) {
        _releaseDailyReward();
    }

    function getPoolShare()
        external
        view
        returns (address[] memory, uint256[] memory)
    {
        require(distributableReward > 0, "no distributable reward");

        uint256 currentDay = block.timestamp / 1 days;
        require(currentDay > lastDistributionDay, "already distributed");

        uint256 poolCount = stakingPools.length;
        require(poolCount > 0, "no pools");

        address[] memory addresses = new address[](poolCount);
        uint256[] memory shares = new uint256[](poolCount);

        uint256 totalWeight = 0;
        uint256[] memory weights = new uint256[](poolCount);

        for (uint256 i = 0; i < poolCount; i++) {
            weights[i] = poolWeights[stakingPools[i]];
            totalWeight += weights[i];
        }

        if (totalWeight <= 0) return (addresses, shares);

        uint256 amountToDistribute = distributableReward;

        uint256 remaining = amountToDistribute;

        for (uint256 i = 0; i < poolCount; i++) {
            if (weights[i] <= 0) {
                addresses[i] = stakingPools[i];
                shares[i] = 0;
            } else {
                uint256 share = (weights[i] * amountToDistribute) / totalWeight;
                addresses[i] = stakingPools[i];
                shares[i] = share;
                remaining -= share;
            }
        }
        return (addresses, shares);
    }

    function notifyRewardReceived(
        address pool,
        uint256 amount
    ) external payable onlyRole(BACKGROUND_ROLE) {
        _distributeToPool(pool, amount, msg.value);
        distributableReward = distributableReward - amount;
        poolWeights[pool] = 0;
    }

    function notifyRewardReceivedFee(
        address pool,
        uint256 amount
    ) external view returns (uint256 klFee) {
        uint64 chainSelector = stakingPoolchainSelector[pool];
        klFee = IRewardCCIP(rewardCCIP).notifyRewardReceivedFee(
            pool,
            chainSelector,
            amount
        );
    }

    /**
     * @notice 向单个池分发奖励（一次性发送总额，由质押池内部细分）
     */
    function _distributeToPool(
        address pool,
        uint256 amount,
        uint256 ethValue
    ) internal {
        if (amount == 0) return;

        // 将奖励代币转入质押池
        // 并不会转入质押池，等到领取的时候，在通过中心发放奖励到用户账户
        uint64 chainSelector = stakingPoolchainSelector[pool];
        // 调用质押池的函数，通知其收到了奖励
        // 把奖励代币分发送到池里
        rewardToken.approve(rewardCCIP, amount);
        IRewardCCIP(rewardCCIP).notifyRewardReceived{value: ethValue}(
            pool,
            chainSelector,
            amount
        );

        emit PoolRewardDistributed(pool, chainSelector, amount);
    }

    /**
     * @notice 提取多余代币（安全兜底）
     */
    function recover(
        address tokenOrZero,
        address recipient
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(recipient != address(0), "Invalid recipient");

        if (tokenOrZero == address(0)) {
            // 回收 ETH
            payable(recipient).transfer(address(this).balance);
        } else {
            // 回收 ERC20
            IERC20 token = IERC20(tokenOrZero);
            token.safeTransfer(recipient, token.balanceOf(address(this)));
        }
    }

    /**
     * @notice 项目方注入激励代币（进入释放池）
     */
    function injectReward(
        uint256 amount
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(amount > 0, "amount=0");

        rewardToken.safeTransferFrom(msg.sender, address(this), amount);
        rewardReserve += amount;

        emit RewardInjected(msg.sender, amount);
    }

    function setDailyReleaseAmount(
        uint256 amount
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        dailyReleaseAmount = amount;
        emit DailyReleaseAmountUpdated(amount);
    }

    function _releaseDailyReward() internal {
        if (dailyReleaseAmount <= 0) {
            return;
        }

        uint256 currentDay = block.timestamp / 1 days;
        if (currentDay <= lastReleaseDay) {
            return; // 当天已释放
        }

        if (rewardReserve == 0) {
            return;
        }

        uint256 releaseAmount = dailyReleaseAmount;
        if (releaseAmount > rewardReserve) {
            releaseAmount = rewardReserve;
        }

        rewardReserve -= releaseAmount;
        distributableReward += releaseAmount;
        lastReleaseDay = currentDay;

        emit DailyReleaseExecuted(currentDay, releaseAmount);
    }

    function builderEvm2AnyMessageAndFees(
        uint64 mainChainSelector,
        address receiver,
        bytes memory data,
        uint256 gasLimit,
        bool allowOutOfOrderExecution,
        Client.EVMTokenAmount[] memory tokenAmounts
    )
        internal
        view
        returns (
            Client.EVM2AnyMessage memory evm2AnyMessage,
            uint256 fees,
            address tokenGas
        )
    {
        tokenGas = address(0);
        // Create an EVM2AnyMessage struct in memory with necessary information for sending a cross-chain message
        evm2AnyMessage = Client.EVM2AnyMessage({
            receiver: abi.encode(receiver), // ABI-encoded receiver address
            data: data, // ABI-encoded string
            tokenAmounts: tokenAmounts, // Empty array indicating no tokens are being sent
            extraArgs: Client._argsToBytes(
                // Additional arguments, setting gas limit and allowing out-of-order execution.
                // Best Practice: For simplicity, the values are hardcoded. It is advisable to use a more dynamic approach
                // where you set the extra arguments off-chain. This allows adaptation depending on the lanes, messages,
                // and ensures compatibility with future CCIP upgrades. Read more about it here:
                // https://docs.chain.link/ccip/concepts/best-practices/evm#using-extraargs
                Client.GenericExtraArgsV2({
                    gasLimit: gasLimit, // Gas limit for the callback on the destination chain
                    allowOutOfOrderExecution: allowOutOfOrderExecution // Allows the message to be executed out of order relative to other messages
                })
                // from
                // the same sender
            ),
            // Set the feeToken  address, indicating LINK will be used for fees
            feeToken: tokenGas
        });

        // Get the fee required to send the message
        fees = routerClient.getFee(mainChainSelector, evm2AnyMessage);

        return (evm2AnyMessage, fees, tokenGas);
    }

    function _ccipReceive(
        Client.Any2EVMMessage calldata message
    ) internal virtual override {}

    function supportsInterface(
        bytes4 interfaceId
    )
        public
        view
        virtual
        override(AccessControlUpgradeable, CCIPReceiver)
        returns (bool)
    {
        return
            interfaceId == type(IAny2EVMMessageReceiver).interfaceId ||
            AccessControlUpgradeable.supportsInterface(interfaceId) ||
            CCIPReceiver.supportsInterface(interfaceId);
    }

    function _authorizeUpgrade(
        address newImplementation
    ) internal virtual override onlyRole(UPGRADER_ROLE) {}
}
