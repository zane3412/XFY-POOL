// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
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

interface IVeXFY {
    function getLockInfo(
        address user
    )
        external
        view
        returns (uint256 amount, uint256 unlockTime, uint256 veBalance);
}

/**
 * @title Referral System
 * @notice 独立推荐人系统，供主协议（如 StakingPool）调用
 * - 用户只能绑定一次推荐人
 * - 推荐奖励有每日上限（滚动 24 小时）
 * - 奖励以指定代币（如 XFY 或 USDT）发放
 */
contract Referral is
    Initializable,
    AccessControlUpgradeable,
    CCIPReceiver,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;
    using Math for uint256;

    struct LevelConfig {
        uint32 minInviteCount;
        uint256 minInviteUSD; // 1e18
        uint16 referrerFeeBps; // 推荐人分成（20% = 2000）
        uint16 refereeFeeBps; // 被邀请人分成（5% = 500）
    }

    mapping(uint8 => LevelConfig) public levelConfigs;

    struct ReferrerStats {
        uint32 inviteCount; // 推荐人数
        uint256 totalInviteUSD; // 累计邀请质押 USD（1e18）
        uint8 level; // 当前等级
        bool manualLevel; // 是否手动等级
    }

    /* ========== 状态变量 ========== */
    IERC20 public rewardToken; // 奖励代币（如 XFY 或 USDT）
    uint256 public referralRate; // 推荐比例（单位：1e18，如 5% = 5e16）
    uint256 public dailyRewardCap; // 每日上限（如 50,000 XFY）

    // user => referrer
    mapping(address => address) public referrers;

    // referrer => pending rewards
    mapping(address => uint256) public pendingRewards;
    mapping(address => uint256) public totalRewardsEarned;

    mapping(address => ReferrerStats) public referrerStats;
    mapping(address => mapping(address => bool)) public countedInvite;

    // referrer => (lastUpdate, accumulatedIn24h)
    mapping(address => uint256) public lastUpdateTime;
    mapping(address => uint256) public accumulatedRewards;

    address public treasury;

    address public veXFY;
    uint256 public minReferrerLockedAmount; // 推荐人最低锁仓 XFY 数量
    uint256 public minReferrerVeBalance; // 推荐人最低 veXFY 数量
    bool public requireActiveLockForReferrer; // 是否启用推荐人锁仓门槛

    mapping(address => bool) public manualReferrerBypassLock;

    /* ========== 事件 ========== */
    event ReferrerBound(address indexed user, address indexed referrer);
    event ReferralRewardRecorded(
        address indexed referrer,
        address indexed user,
        uint256 baseAmount,
        uint256 rewardAmount,
        uint256 remainingCap
    );
    event RewardClaimed(address indexed referrer, uint256 amount);

    event EarlyRedemptionRewardRecorded(
        address indexed referrer,
        address indexed user,
        uint256 penaltyAmount, // 原始罚金总额
        uint256 rewardAmount, // 实际发放的奖励金额
        uint256 remainingCap // 分配后剩余的日上限额度
    );

    /* ========== 修饰器 ========== */

    /*============角色=============*/
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    /* ========== 构造函数 ========== */
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    uint256 public init;

    function initialize(
        address _router,
        address _defaultAdmin
    ) public virtual initializer {
        __AccessControl_init();
        __CCIPReceiver_init(_router);
        init = 10;
        _grantRole(DEFAULT_ADMIN_ROLE, _defaultAdmin);
        _grantRole(UPGRADER_ROLE, _defaultAdmin);

        setLevelConfigs();
    }

    function setTreasury(
        address _treasury
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        treasury = _treasury;
    }

    function setReferrerLockRequirement(
        address _veXFY,
        uint256 _minReferrerLockedAmount,
        uint256 _minReferrerVeBalance,
        bool _requireActiveLockForReferrer
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        veXFY = _veXFY;
        minReferrerLockedAmount = _minReferrerLockedAmount;
        minReferrerVeBalance = _minReferrerVeBalance;
        requireActiveLockForReferrer = _requireActiveLockForReferrer;
    }

    function setLevelConfigs() public onlyRole(DEFAULT_ADMIN_ROLE)  {
        // 0 人也有奖励（基础等级）
        levelConfigs[0] = LevelConfig(
            0, // minInviteCount
            0, // minInviteUSD
            1000, // 推荐人 10%
            300 // 被邀请人 3%
        );

        levelConfigs[1] = LevelConfig(10, 5_000e18, 2000, 500);

        levelConfigs[2] = LevelConfig(25, 25_000e18, 3000, 1000);

        levelConfigs[3] = LevelConfig(50, 100_000e18, 4000, 1500);

        levelConfigs[4] = LevelConfig(100, 300_000e18, 5000, 2000);
    }

    /**
     * @notice 设置用户等级
     * @param _index 等级索引
     * @param _levelConfig 等级配置
     */
    function addLevelConfig(
        uint8 _index,
        LevelConfig calldata _levelConfig
    ) public onlyRole(DEFAULT_ADMIN_ROLE) {
        levelConfigs[_index] = _levelConfig;
    }

    /**
     * @notice 设置用户等级
     * @param _referrer 推荐人地址
     * @param _level 等级
     */
    function settingUserLevel(
        address _referrer,
        uint8 _level
    ) public onlyRole(DEFAULT_ADMIN_ROLE) {
        ReferrerStats storage stats = referrerStats[_referrer];
        stats.level = _level;
        stats.manualLevel = true;
        manualReferrerBypassLock[_referrer] = true;
    }

    function setReferrerLockBypass(
        address _referrer,
        bool _bypass
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        manualReferrerBypassLock[_referrer] = _bypass;
    }

    function clearManualUserLevel(
        address _referrer
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        ReferrerStats storage stats = referrerStats[_referrer];
        stats.manualLevel = false;

        uint8 autoLevel = _calculateLevel(
            stats.inviteCount,
            stats.totalInviteUSD
        );
        stats.level = autoLevel;
    }

    function isQualifiedReferrer(address referrer) public view returns (bool) {
        if (referrer == address(0)) return false;

        // 管理员手动豁免锁仓检测
        if (manualReferrerBypassLock[referrer]) {
            return true;
        }

        if (!requireActiveLockForReferrer) {
            return true;
        }

        if (veXFY == address(0)) {
            return false;
        }

        (uint256 lockedAmount, uint256 unlockTime, uint256 veBalance) = IVeXFY(
            veXFY
        ).getLockInfo(referrer);

        // 必须是有效锁仓
        if (unlockTime <= block.timestamp) {
            return false;
        }

        // 如果设置了最少锁仓数量，则检查
        if (
            minReferrerLockedAmount > 0 &&
            lockedAmount < minReferrerLockedAmount
        ) {
            return false;
        }

        // 如果设置了最少 ve 数量，则检查
        if (minReferrerVeBalance > 0 && veBalance < minReferrerVeBalance) {
            return false;
        }

        return true;
    }

    /* ========== 用户操作 ========== */
    /**
     * @notice 用户绑定推荐人（仅首次有效）
     * @param referrer 推荐人地址
     */
    function bindReferrer(address referrer) external {
        if (
            referrer != address(0) &&
            referrer != msg.sender &&
            referrers[msg.sender] == address(0) &&
            isQualifiedReferrer(referrer)
        ) {
            referrers[msg.sender] = referrer;
            emit ReferrerBound(msg.sender, referrer);
        }
    }

    function bindUserReferrer(address user, address referrer) external {
        require(msg.sender == treasury, "not is treasury");
        if (
            referrer != address(0) &&
            referrer != user &&
            referrers[user] == address(0) &&
            isQualifiedReferrer(referrer)
        ) {
            referrers[user] = referrer;
            emit ReferrerBound(user, referrer);
        }
    }

    /**
     * @notice 推荐人领取奖励
     */
    function claimRewards() external {
        uint256 amount = pendingRewards[msg.sender];
        require(amount > 0, "Referral: no rewards to claim");

        pendingRewards[msg.sender] = 0;
        //TODO 应该是usdc提取
        rewardToken.safeTransfer(msg.sender, amount);
        emit RewardClaimed(msg.sender, amount);
    }

    function getReferrerStats(
        address referrer
    ) public view returns (LevelConfig memory) {
        ReferrerStats storage stats = referrerStats[referrer];

        uint8 levelToUse = stats.manualLevel
            ? stats.level
            : _calculateLevel(stats.inviteCount, stats.totalInviteUSD);

        return levelConfigs[levelToUse];
    }

    function onProtocolFeeGenerated(
        address token,
        address user, // 被邀请人
        uint256 stakeUSD, // 本次质押 USD（1e18）
        uint256 protocolFee // 本次产生的协议费（rewardToken 精度）
    ) external returns (uint256) {
        require(msg.sender == treasury, "not is treasury");
        if (user == address(0) || protocolFee == 0) return 0;

        address referrer = referrers[user];
        if (referrer == address(0)) return 0;

        bool qualified = isQualifiedReferrer(referrer);

        /* ========= 1. 更新推荐人统计（防重复计数） ========= */
        ReferrerStats storage stats = referrerStats[referrer];

        // 1️⃣ 邀请人数：一个 user 只算一次
        if (!countedInvite[referrer][user]) {
            countedInvite[referrer][user] = true;
            stats.inviteCount += 1;
        }

        // 2️⃣ 邀请 USD：每次 stake 都累计
        stats.totalInviteUSD += stakeUSD;

        /* ========= 2. 计算并更新等级 ========= */
        if (!stats.manualLevel) {
            uint8 newLevel = _calculateLevel(
                stats.inviteCount,
                stats.totalInviteUSD
            );
            if (newLevel != stats.level) {
                stats.level = newLevel;
            }
        }

        LevelConfig memory cfg = levelConfigs[stats.level];

        /* ========= 3. 计算原始分成 ========= */
        uint256 rawReferrerShare = qualified
            ? (protocolFee * cfg.referrerFeeBps) / 10_000
            : 0;

        uint256 refereeShare = (protocolFee * cfg.refereeFeeBps) / 10_000;

        /* ========= 4. 应用每日上限（只限制推荐人） ========= */
        uint256 currentAccumulated = accumulatedRewards[referrer];
        uint256 lastUpdate = lastUpdateTime[referrer];

        // 滚动 24h
        if (block.timestamp >= lastUpdate + 24 hours) {
            currentAccumulated = 0;
        }

        uint256 remainingCap = dailyRewardCap > currentAccumulated
            ? dailyRewardCap - currentAccumulated
            : 0;

        uint256 actualReferrerShare = rawReferrerShare > remainingCap
            ? remainingCap
            : rawReferrerShare;

        /* ========= 5. 状态更新 ========= */
        if (actualReferrerShare > 0) {
            pendingRewards[referrer] += actualReferrerShare;
            accumulatedRewards[referrer] =
                currentAccumulated +
                actualReferrerShare;
            lastUpdateTime[referrer] = block.timestamp;

            totalRewardsEarned[referrer] += actualReferrerShare;
        }

        // 被邀请人不受 cap 影响
        if (refereeShare > 0) {
            pendingRewards[user] += refereeShare;
        }

        //IERC20(token).transferFrom(msg.sender, address(this), actualReferrerShare + refereeShare);

        return actualReferrerShare + refereeShare;
    }

    /**
     * @notice 主协议在用户提前赎回时调用，按推荐人等级的 referrerFeeBps 分配罚金奖励
     * @dev 奖励 = penaltyAmount * (levelConfig.referrerFeeBps / 10_000)
     *      仅推荐人获得，受 dailyRewardCap 限制
     * @param user 被赎回的用户（被邀请人）
     * @param penaltyAmount 提前赎回罚金总额（以 rewardToken 精度计）
     * @return actualReward 实际发放的奖励金额
     */
    function onEarlyRedemptionPenalty(
        address user,
        uint256 penaltyAmount
    ) external returns (uint256 actualReward) {
        require(msg.sender == treasury, "Referral: caller not treasury");
        if (user == address(0) || penaltyAmount == 0) return 0;

        address referrer = referrers[user];
        if (referrer == address(0)) return 0;
        if (!isQualifiedReferrer(referrer)) return 0;
        // 获取推荐人当前等级配置
        ReferrerStats storage stats = referrerStats[referrer];
        uint8 currentLevel = stats.manualLevel
            ? stats.level
            : _calculateLevel(stats.inviteCount, stats.totalInviteUSD);
        LevelConfig memory cfg = levelConfigs[currentLevel];

        // 计算推荐人应得奖励：penaltyAmount × referrerFeeBps
        uint256 rawReward = (penaltyAmount * cfg.referrerFeeBps) / 10_000;
        if (rawReward == 0) return 0;

        // 应用 24 小时滚动日上限
        uint256 currentAccumulated = accumulatedRewards[referrer];
        uint256 lastUpdate = lastUpdateTime[referrer];

        if (block.timestamp >= lastUpdate + 24 hours) {
            currentAccumulated = 0;
        }

        uint256 remainingCap = dailyRewardCap > currentAccumulated
            ? dailyRewardCap - currentAccumulated
            : 0;

        actualReward = rawReward > remainingCap ? remainingCap : rawReward;
        if (actualReward == 0) return 0;

        // 更新状态
        pendingRewards[referrer] += actualReward;
        accumulatedRewards[referrer] = currentAccumulated + actualReward;
        lastUpdateTime[referrer] = block.timestamp;
        totalRewardsEarned[referrer] += actualReward;

        // 🔥 Emit 事件（使用分配前的剩余额度，或分配后的，这里按常见习惯用分配前）
        emit EarlyRedemptionRewardRecorded(
            referrer,
            user,
            penaltyAmount,
            actualReward,
            remainingCap - actualReward // 剩余可用额度（分配后）
        );

        return actualReward;
    }

    function _calculateLevel(
        uint32 inviteCount,
        uint256 totalUSD
    ) internal pure returns (uint8) {
        if (inviteCount >= 100 && totalUSD >= 300_000e18) return 4;

        if (inviteCount >= 50 && totalUSD >= 100_000e18) return 3;

        if (inviteCount >= 25 && totalUSD >= 25_000e18) return 2;

        if (inviteCount >= 10 && totalUSD >= 5_000e18) return 1;

        return 0;
    }

    /* ========== 协议调用（核心） ========== */
    /**
     * @notice 主协议调用：记录推荐奖励
     * @dev 必须由 owner（即主协议）调用
     * @param user 被推荐人
     * @param baseAmount 基础金额（用于计算 5%）
     */
    function recordReferralReward(
        address user,
        uint256 baseAmount
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        address referrer = referrers[user];
        if (referrer == address(0) || baseAmount == 0) return;

        // 计算原始推荐奖励
        uint256 rawReward = (baseAmount * referralRate) / 1e18;
        if (rawReward == 0) return;

        // 更新 24h 累计值（滚动窗口）
        uint256 currentAccumulated = accumulatedRewards[referrer];
        uint256 lastUpdate = lastUpdateTime[referrer];

        if (block.timestamp >= lastUpdate + 24 hours) {
            currentAccumulated = 0;
        }

        uint256 remainingCap = dailyRewardCap > currentAccumulated
            ? dailyRewardCap - currentAccumulated
            : 0;

        uint256 actualReward = rawReward.min(remainingCap);
        if (actualReward == 0) return;

        // 更新状态
        pendingRewards[referrer] += actualReward;
        accumulatedRewards[referrer] = currentAccumulated + actualReward;
        lastUpdateTime[referrer] = block.timestamp;

        emit ReferralRewardRecorded(
            referrer,
            user,
            baseAmount,
            actualReward,
            remainingCap
        );
    }

    /* ========== 管理员功能 ========== */
    function updateRewardToken(
        address _token
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        rewardToken = IERC20(_token);
    }

    function updateReferralRate(
        uint256 _rate
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        referralRate = _rate;
    }

    function updateDailyCap(
        uint256 _cap
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        dailyRewardCap = _cap;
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
