// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;


import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "../base/ReentrancyGuardUpgradeable.sol";

import {
    ERC20Upgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {
    AccessControlUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {
    UUPSUpgradeable
} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {
    Initializable
} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";

/**
 * @title veXFY
 * @notice 用户通过锁定 XFY 代币获得不可转让的 veXFY，用于治理加成和推荐资格。
 */
contract veXFY is
    Initializable,
    ERC20Upgradeable,
    ReentrancyGuardUpgradeable,
    AccessControlUpgradeable,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;

    // 状态变量
    IERC20 public XFY;

    address public stakingPool;

    uint256 public constant MAX_LOCK_DURATION = 1460 days; // 4 years
    uint256 public constant MIN_LOCK_DURATION = 7 days; // 1 week

    struct LockInfo {
        uint256 amount; // 锁仓的 XFY 数量
        uint256 unlockTime; // 解锁时间戳（Unix 秒）
    }

    mapping(address => LockInfo) public locks;

    // 事件
    event Locked(address indexed user, uint256 amount, uint256 duration);
    event Unlocked(address indexed user, uint256 amount);
    event ReferrerBound(address indexed user, address indexed referrer);

    /*============角色=============*/
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _xfy,
        address _stakingPool,
        address _defaultAdmin
    ) public virtual initializer {
        XFY = IERC20(_xfy);
        stakingPool = _stakingPool;
        __AccessControl_init();
        __ERC20_init("XFY Boost Token", "bXFY");
        _grantRole(DEFAULT_ADMIN_ROLE, _defaultAdmin);
        _grantRole(UPGRADER_ROLE, _defaultAdmin);
        _ReentrancyGuard_init();
    }

    /**
     * @notice 首次创建锁仓（必须无现有锁）
     */
    function createLock(
        uint256 amount,
        uint256 duration
    ) external nonReentrant {
        require(amount > 0, "Amount zero");
        require(duration >= MIN_LOCK_DURATION, "Min lock 1 week");
        require(duration <= MAX_LOCK_DURATION, "Max lock 4 years");

        LockInfo storage lock = locks[msg.sender];
        require(lock.amount == 0, "Already locked"); // 必须是首次

        XFY.safeTransferFrom(msg.sender, address(this), amount);

        uint256 unlockTime = block.timestamp + duration;
        uint256 veAmount = (amount * duration) / MAX_LOCK_DURATION;
        require(veAmount > 0, "veAmount too small");

        lock.amount = amount;
        lock.unlockTime = unlockTime;

        _mint(msg.sender, veAmount);
        emit Locked(msg.sender, amount, duration);
    }

    /**
     * @notice 增加锁仓金额（不改变解锁时间）
     */
    function increaseAmount(uint256 amount) external nonReentrant {
        require(amount > 0, "Amount zero");
        LockInfo storage lock = locks[msg.sender];
        require(lock.amount > 0, "No existing lock");
        require(block.timestamp < lock.unlockTime, "Lock expired");

        XFY.safeTransferFrom(msg.sender, address(this), amount);

        // 计算新增 ve：按剩余时间比例
        uint256 remaining = lock.unlockTime - block.timestamp;
        uint256 veAmount = (amount * remaining) / MAX_LOCK_DURATION;
        require(veAmount > 0, "Too close to expiry");

        lock.amount += amount;
        _mint(msg.sender, veAmount);

        emit Locked(msg.sender, amount, remaining); // duration = 剩余时间
    }

    /**
     * @notice 延长锁仓时间（不改变金额）
     * @param newUnlockTime 新的解锁时间戳（必须 > 当前 unlockTime 且 <= now + 4年）
     */
    function increaseUnlockTime(uint256 newUnlockTime) external nonReentrant {
        LockInfo storage lock = locks[msg.sender];
        require(lock.amount > 0, "No existing lock");
        require(block.timestamp < lock.unlockTime, "Lock expired");
        require(newUnlockTime > lock.unlockTime, "Cannot reduce time");
        require(
            newUnlockTime <= block.timestamp + MAX_LOCK_DURATION,
            "Exceeds max duration"
        );

        uint256 oldRemaining = lock.unlockTime - block.timestamp;
        uint256 newRemaining = newUnlockTime - block.timestamp;

        // 销毁旧 ve 中“即将失效”的部分？不，Curve 是直接 mint 差额！
        // 实际上：ve 总量 = amount * (unlockTime - now) / MAX
        // 所以只需 mint 差额：amount * (newRemaining - oldRemaining) / MAX
        uint256 veDelta = (lock.amount * (newRemaining - oldRemaining)) /
            MAX_LOCK_DURATION;
        require(veDelta > 0, "Delta too small");

        lock.unlockTime = newUnlockTime;
        _mint(msg.sender, veDelta);

        emit Locked(msg.sender, 0, newRemaining - oldRemaining); // amount=0 表示纯延时
    }

    /**
     * @notice 提取已到期的锁仓 XFY（销毁全部 veXFY）
     */
    function withdraw() external nonReentrant {
        LockInfo storage lock = locks[msg.sender];
        require(lock.amount > 0, "No active lock");
        require(block.timestamp >= lock.unlockTime, "Lock not expired");

        uint256 amount = lock.amount;
        uint256 veBalance = balanceOf(msg.sender);

        delete locks[msg.sender];
        _burn(msg.sender, veBalance);
        XFY.safeTransfer(msg.sender, amount);

        emit Unlocked(msg.sender, amount);
    }

    /**
     * @notice 查询某用户的当前锁仓信息
     * @dev 可在链下或前端调用
     * @return amount 锁仓的 XFY 数量
     * @return unlockTime 解锁时间戳
     * @return veBalance 当前 veXFY 余额（动态值）
     */
    function getLockInfo(
        address user
    )
        external
        view
        returns (uint256 amount, uint256 unlockTime, uint256 veBalance)
    {
        LockInfo memory lock = locks[user];
        amount = lock.amount;
        unlockTime = lock.unlockTime;
        veBalance = balanceOf(user); // 注意：这是当前 ve 余额（可能因时间衰减？但你的模型是静态 mint）
        // 注：你的模型是“一次性 mint”，ve 不随时间衰减，所以 balanceOf 是准确的
    }



    // ===== 重写 mint/burn 以同步奖励状态 =====
    /**
     * @dev 拦截所有余额变动（包括 mint、burn、transfer）
     *      在余额更新前同步奖励状态
     */
    function _update(
        address from,
        address to,
        uint256 value
    ) internal override {
        // ===== 关键新增 =====
        if (from != address(0) && to != address(0)) {
            revert("NON_TRANSFERABLE");
        }

        super._update(from, to, value);
    }


    function _authorizeUpgrade(
        address newImplementation
    ) internal virtual override onlyRole(UPGRADER_ROLE) {}
}
