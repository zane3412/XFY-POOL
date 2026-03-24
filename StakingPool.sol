// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "../base/ReentrancyGuardUpgradeable.sol";
import "./IYieldAdapter.sol";
import "./ProtocolTypes.sol";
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

// 自定义错误
error InvalidAsset();
error InvalidAmount();
error InvalidLockDuration();
error VaultNotInitialized();
error VaultExists();
error AssetMismatch();
error NoPTToRedeem();
error Unauthorized();
error InvalidYTToken();
error AlreadySet();
error InsufficientYTBalance();
error InsufficientBalance();
error MaturityNotAllowed();

interface IOracle {
    function getPrice(address asset) external view returns (uint256 price);
    function getFeedDecimals(address asset) external view returns (uint8);
}

interface ISwapExecutor {
    function swapSmart(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMinimum
    ) external returns (uint256 amountOut);
    function getMinOutSmart(
        address tokenIn,
        address tokenOut,
        uint256 amountIn
    )
        external
        returns (
            uint256 quoteOut,
            uint256 minOut,
            bytes memory path,
            address mid,
            uint24 fee1,
            uint24 fee2
        );
}

interface IVaultFactory {
    function deployVaultTokens(
        string memory symbol,
        string memory matStr,
        address pool,
        uint256 maturity
    ) external returns (address pt, address yt);
}

// 定义通用的 Token 接口，主合约以后只通过接口操作 Token
interface IERC20Mintable {
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IStakeingCCIP {
    function reportPoolWeight(
        uint256 weight,
        uint256 xfyAmount
    ) external payable;
    function reportPoolWeightFee(
        uint256 weight,
        uint256 xfyAmount
    ) external view returns (uint256);
    function sendRewards(
        address recipient,
        uint256 amount,
        uint64 targetSelector
    ) external payable;
    function sendRewardsFee(
        address recipient,
        uint256 amount,
        uint64 targetSelector
    ) external view returns (uint256 klFee);
    function deposit(
        address user,
        address referrer,
        address token,
        uint256 fee,
        uint256 amount,
        uint256 tokenType
    ) external payable;
    function depositFee(
        address user,
        address referrer,
        address token,
        uint256 fee,
        uint256 amount,
        uint256 tokenType
    ) external view returns (uint256 klFee);
}

interface IStakingUtils {
    struct Vault {
        uint256 startTime;
        bool initialized;
        address asset;
        address ptToken;
        address ytToken;
        uint256 totalStaked;
        uint256 totalPTSupply;
        uint256 totalYTSupply;
        uint256 lockDuration;
        uint256 allowStakeTime;
        uint256 maturity;
    }

    function uintToString(uint256 value) external pure returns (string memory);

    function convertToUsdc(
        uint256 amount,
        uint256 price,
        uint8 tokenDecimals,
        uint8 feedDecimals
    ) external pure returns (uint256);

    function calculatePendingRewards(
        uint256 ytBal,
        uint256 rpt,
        uint256 snap
    ) external pure returns (uint256);

    function calculateRedeemAmount(
        uint256 fullAmount,
        uint256 startTime,
        uint256 maturity,
        uint256 currentTime
    ) external pure returns (uint256 redeemAmount, uint256 penaltyAmount);

    function getTotalWeightInUSD(
        address oracle,
        address pool,
        bool isFilter
    ) external view returns (uint256 totalWeightUSD);

    function getAssetMaturityWeights(
        address pool,
        address oracle,
        bool isFilter
    )
        external
        view
        returns (
            address[] memory assets,
            uint256[] memory maturities,
            uint256[] memory weights
        );
}

contract StakingPool is
    Initializable,
    ReentrancyGuardUpgradeable,
    AccessControlUpgradeable,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;

    address public oracle;
    address public veXFY;
    address public aaveV3;
    address public usdc;
    address public treasury;
    address public swapExecutor;
    address public stakeCCIPAddress;
    address public stakingUtilsAddress;
    address public vaultFactory;
    IERC20 public rewardToken;

    bool public isHub;
    bool public isTest;
    uint256 public FEE_BPS;
    bool public isFilter;

    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    bytes32 public constant REPORT_ROLE = keccak256("REPORT_ROLE");

    struct UserPosition {
        bool exists;
    }

    uint8 public constant USDC_DECIMALS = 6;

    mapping(address => mapping(uint256 => IStakingUtils.Vault)) public vaults;

    // 替换 EnumerableSet
    address[] private _activeAssetsList;
    mapping(address => bool) public _activeAssetsMap;

    uint256[] private _maturitiesList;
    mapping(uint256 => bool) public _maturitiesMap;

    struct UserVaultInfo {
        address asset;
        uint256 maturity;
    }
    mapping(address => UserVaultInfo[]) public _userVaultsList; // 用户持有 vault 列表
    mapping(address => mapping(address => mapping(uint256 => bool)))
        private _userVaultsMap;

    mapping(uint256 => mapping(address => uint256)) public rewardPerYTStored;
    mapping(uint256 => mapping(address => mapping(address => uint256)))
        public userRewardPerYTStored;
    mapping(address => uint256) public accruedRewards;
    mapping(address => uint256) public totalPrincipalByAsset;

    uint256 public constant MIN_LOCK = 7 days;
    uint256 public constant MAX_LOCK = 365 days;
    uint256 public constant MATURITY_GRANULARITY = 1 days;

    mapping(address => address) public ytToAsset;

    event VaultCreated(
        address indexed asset,
        uint256 maturity,
        address pt,
        address yt
    );
    event Staked(
        address indexed user,
        address indexed asset,
        uint256 maturity,
        uint256 amount,
        uint256 fee
    );
    event Redeemed(
        address indexed user,
        address indexed asset,
        uint256 maturity,
        uint256 amount,
        uint256 fee
    );
    event RewardClaimed(
        address indexed user,
        uint64 chainSelector,
        uint256 amount
    );
    event WithdrawStepExecuted(address indexed asset, uint256 amount);

    event SwapSmartStepExecuted(
        address indexed assetIn,
        address indexed assetOut,
        uint256 amountIn,
        uint256 amountOut
    );

    function initialize(
        address _oracle,
        address _defaultAdmin,
        address _rewardToken
    ) public initializer {
        oracle = _oracle;
        FEE_BPS = 20;
        rewardToken = IERC20(_rewardToken);
        __AccessControl_init();
        _grantRole(DEFAULT_ADMIN_ROLE, _defaultAdmin);
        _ReentrancyGuard_init();
        _grantRole(UPGRADER_ROLE, _defaultAdmin);
    }

    // --- 管理函数 ---
    function setOracle(address _oracle) public onlyRole(DEFAULT_ADMIN_ROLE) {
        oracle = _oracle;
    }

    function addAssetsAllow(address asset) public onlyRole(DEFAULT_ADMIN_ROLE) {
        IERC20(asset).approve(swapExecutor, type(uint256).max);
    }

    function setAdmin(
        address _defaultAdmin
    ) public onlyRole(DEFAULT_ADMIN_ROLE) {
        _grantRole(DEFAULT_ADMIN_ROLE, _defaultAdmin);
    }

    function setReportRole(
        address reportRoleAddress
    ) public onlyRole(DEFAULT_ADMIN_ROLE) {
        _grantRole(REPORT_ROLE, reportRoleAddress);
    }

    function setStakingUtilsAddress(
        address _stakingUtilsAddress
    ) public onlyRole(DEFAULT_ADMIN_ROLE) {
        stakingUtilsAddress = _stakingUtilsAddress;
    }

    function setVaultFactory(
        address _vaultFactory
    ) public onlyRole(DEFAULT_ADMIN_ROLE) {
        vaultFactory = _vaultFactory;
    }

    function setStakeCCIP(
        address _stakeCCIPAddress
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        stakeCCIPAddress = _stakeCCIPAddress;
    }
    function setVeXFY(address _veXFY) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (veXFY != address(0)) revert AlreadySet();
        veXFY = _veXFY;
    }
    function setAaveV3(address _aaveV3) external onlyRole(DEFAULT_ADMIN_ROLE) {
        aaveV3 = _aaveV3;
    }
    function setSwapRouter(
        address _executor,
        address _usdc
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        swapExecutor = _executor;
        usdc = _usdc;
    }
    function setTreasury(
        address _treasury
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        treasury = _treasury;
    }
    function setHub(bool _isHub) external onlyRole(DEFAULT_ADMIN_ROLE) {
        isHub = _isHub;
    }
    function setTest(bool _isTest) external onlyRole(DEFAULT_ADMIN_ROLE) {
        isTest = _isTest;
    }

    function _addUserVault(
        address user,
        address asset,
        uint256 maturity
    ) internal virtual {
        if (!_userVaultsMap[user][asset][maturity]) {
            _userVaultsMap[user][asset][maturity] = true;
            _userVaultsList[user].push(
                UserVaultInfo({asset: asset, maturity: maturity})
            );
        }
    }

    function _removeUserVault(
        address user,
        address asset,
        uint256 maturity
    ) internal virtual {
        if (_userVaultsMap[user][asset][maturity]) {
            _userVaultsMap[user][asset][maturity] = false;
            UserVaultInfo[] storage list = _userVaultsList[user];
            for (uint256 i = 0; i < list.length; i++) {
                if (list[i].asset == asset && list[i].maturity == maturity) {
                    list[i] = list[list.length - 1];
                    list.pop();
                    break;
                }
            }
        }
    }

    // --- 核心逻辑 ---
    // function stake(
    //     address asset,
    //     uint256 total_amount,
    //     uint256 maturity,
    //     address referrer
    // ) external payable virtual nonReentrant returns (uint256 maturity1) {
    //     if (asset == address(0)) revert InvalidAsset();
    //     if (total_amount == 0) revert InvalidAmount();

    //     IStakingUtils.Vault storage v = vaults[asset][maturity];
    //     if (!v.initialized) {
    //         //_createVault(asset, maturity, lockDuration, lockDuration);
    //         revert VaultNotInitialized();
    //     }

    //     //如果超过质押时间则不允许质押
    //     if (block.timestamp > v.allowStakeTime) {
    //         revert MaturityNotAllowed();
    //     }

    //     IERC20(asset).safeTransferFrom(msg.sender, address(this), total_amount);
    //     uint256 fee = (total_amount * FEE_BPS) / 10000;
    //     uint256 amount = total_amount - fee;

    //     toTreasury(
    //         asset,
    //         fee,
    //         amount,
    //         referrer,
    //         ProtocolTypes.SPLIT_FEE,
    //         msg.value
    //     );

    //     // 先更新奖励
    //     _updateReward(msg.sender);

    //     // mint 之前记录 snapshot
    //     userRewardPerYTStored[maturity][asset][msg.sender] = rewardPerYTStored[
    //         maturity
    //     ][asset];

    //     uint256 normalized = amount *
    //         (10 ** (18 - IERC20Metadata(asset).decimals()));
    //     v.totalStaked += amount;
    //     v.totalPTSupply += normalized;
    //     v.totalYTSupply += normalized;
    //     totalPrincipalByAsset[asset] += amount;

    //     IERC20Mintable(v.ptToken).mint(msg.sender, normalized);
    //     IERC20Mintable(v.ytToken).mint(msg.sender, normalized);

    //     IERC20(asset).approve(aaveV3, amount);
    //     IYieldAdapter(aaveV3).deposit(asset, amount);

    //     _addUserVault(msg.sender, asset, maturity);

    //     emit Staked(msg.sender, asset, maturity, amount, fee);
    // }

    function stake(
        address asset,
        uint256 total_amount,
        uint256 maturity,
        address referrer
    ) external payable virtual nonReentrant {
        if (asset == address(0)) revert InvalidAsset();
        if (total_amount == 0) revert InvalidAmount();

        IStakingUtils.Vault storage v = vaults[asset][maturity];
        if (!v.initialized) revert VaultNotInitialized();
        if (block.timestamp > v.allowStakeTime) revert MaturityNotAllowed();

        IERC20(asset).safeTransferFrom(msg.sender, address(this), total_amount);

        uint256 fee = (total_amount * FEE_BPS) / 10000;
        uint256 amount = total_amount - fee;

        toTreasury(
            asset,
            fee,
            amount,
            referrer,
            ProtocolTypes.SPLIT_FEE,
            msg.value
        );

        _addUserVault(msg.sender, asset, maturity);

        // 先把这个 vault 旧奖励结转
        _updateRewardForVault(msg.sender, asset, maturity);

        uint256 normalized = amount *
            (10 ** (18 - IERC20Metadata(asset).decimals()));

        v.totalStaked += amount;
        v.totalPTSupply += normalized;
        v.totalYTSupply += normalized;
        totalPrincipalByAsset[asset] += amount;

        IERC20Mintable(v.ptToken).mint(msg.sender, normalized);
        IERC20Mintable(v.ytToken).mint(msg.sender, normalized);

        // 新增仓位从当前 rpt 开始
        userRewardPerYTStored[maturity][asset][msg.sender] = rewardPerYTStored[
            maturity
        ][asset];

        IERC20(asset).approve(aaveV3, amount);
        IYieldAdapter(aaveV3).deposit(asset, amount);

        emit Staked(msg.sender, asset, maturity, amount, fee);
    }

    function stakeFee(
        address asset,
        uint256 total_amount,
        uint256 maturity,
        address referrer
    ) external view virtual returns (uint256 klFee) {
        require(asset != address(0), "StakingPool: invalid asset");
        require(total_amount > 0, "StakingPool: total_amount must be > 0");

        //扣除0.2拆分费
        uint256 fee = (total_amount * FEE_BPS) / 10000;
        uint256 amount = total_amount - fee;
        //绑定推荐人
        //拆分费转到协议金库
        klFee = toTreasuryFee(
            asset,
            fee,
            amount,
            referrer,
            ProtocolTypes.SPLIT_FEE
        );
    }

    function toTreasuryFee(
        address token,
        uint256 fee,
        uint256 amount,
        address referrer,
        uint256 tokenType
    ) internal view virtual returns (uint256 klFee) {
        //判断是不是在本链还是跨链
        //如果不是usdt转成usdt
        uint256 usdc_amount = fee;
        address sendToken = usdc;
        if (isTest) {
            sendToken = address(rewardToken);
        }

        //要根据token来计算总价值
        uint256 usd_amount = 0;
        if (referrer != address(0)) {
            IOracle oracleContract = IOracle(oracle);
            uint256 price = IOracle(oracle).getPrice(token);
            //usd_amount = (amount * price) / 1e8;
            // 2. 获取关键精度数据
            uint8 feedDecimals = oracleContract.getFeedDecimals(token);
            uint8 tokenDecimals;

            // 安全获取 Token decimals
            try IERC20Metadata(token).decimals() returns (uint8 dec) {
                tokenDecimals = dec;
            } catch {
                tokenDecimals = 18; // 默认 fallback
            }
            usd_amount = IStakingUtils(stakingUtilsAddress).convertToUsdc(
                amount,
                price,
                tokenDecimals,
                feedDecimals
            );
        }

        // IERC20(sendToken).approve(stakeCCIPAddress, usdc_amount);
        klFee = IStakeingCCIP(stakeCCIPAddress).depositFee(
            msg.sender,
            referrer,
            sendToken,
            usdc_amount,
            usd_amount,
            tokenType
        );

        klFee = (klFee * 120) / 100;
    }

    function redeem(
        address asset,
        uint256 maturity,
        uint256 _amount
    ) external payable virtual nonReentrant {
        IStakingUtils.Vault storage v = vaults[asset][maturity];
        if (!v.initialized) revert VaultNotInitialized();

        uint256 ptBal = IERC20Mintable(v.ptToken).balanceOf(msg.sender);
        if (ptBal == 0) revert NoPTToRedeem();
        if (ptBal < _amount) revert InsufficientBalance();

        _updateReward(msg.sender);

        uint256 ytBal = IERC20Mintable(v.ytToken).balanceOf(msg.sender);

        if (ytBal < _amount) {
            revert InsufficientYTBalance();
        }

        IERC20Mintable(v.ytToken).burn(msg.sender, _amount);
        v.totalYTSupply -= _amount;

        uint256 fullAmount = (_amount * v.totalStaked) / v.totalPTSupply;
        uint256 redeemAmount;
        uint256 penaltyAmount = 0;

        if (block.timestamp >= maturity) {
            // 已到期：无罚金，拿回 100%
            redeemAmount = fullAmount;
        } else {
            (redeemAmount, penaltyAmount) = IStakingUtils(stakingUtilsAddress)
                .calculateRedeemAmount(
                    fullAmount,
                    v.startTime,
                    maturity,
                    block.timestamp
                );
        }

        totalPrincipalByAsset[asset] -= fullAmount;
        IYieldAdapter(aaveV3).withdraw(asset, fullAmount, address(this));

        if (fullAmount > redeemAmount) {
            toTreasury(
                asset,
                fullAmount - redeemAmount,
                0,
                address(0),
                ProtocolTypes.REWARD_DISTRIBUTION,
                msg.value
            );
        }

        IERC20Mintable(v.ptToken).burn(msg.sender, _amount);

        v.totalPTSupply -= _amount;
        v.totalStaked -= fullAmount;

        IERC20(asset).safeTransfer(msg.sender, redeemAmount);

        //_removeUserVault(msg.sender, asset, maturity);
        if (IERC20Mintable(v.ytToken).balanceOf(msg.sender) == 0) {
            _removeUserVault(msg.sender, asset, maturity);
        }

        emit Redeemed(
            msg.sender,
            asset,
            maturity,
            redeemAmount,
            fullAmount - redeemAmount
        );
    }

    function redeemFee(
        address asset,
        uint256 maturity,
        uint256 _amount
    ) external view virtual returns (uint256, uint256, uint256) {
        uint256 redeemAmount;
        uint256 fullAmount;
        uint256 fees;
        IStakingUtils.Vault storage v = vaults[asset][maturity];
        if (!v.initialized) revert VaultNotInitialized();

        uint256 ptBal = IERC20Mintable(v.ptToken).balanceOf(msg.sender);
        if (ptBal == 0) revert NoPTToRedeem();
        if (ptBal < _amount) revert InsufficientBalance();

        uint256 ytBal = IERC20Mintable(v.ytToken).balanceOf(msg.sender);

        if (ytBal < _amount) {
            revert InsufficientYTBalance();
        }

        fullAmount = (_amount * v.totalStaked) / v.totalPTSupply;
        redeemAmount;
        uint256 penaltyAmount = 0;

        if (block.timestamp >= maturity) {
            // 已到期：无罚金，拿回 100%
            redeemAmount = fullAmount;
        } else {
            (redeemAmount, penaltyAmount) = IStakingUtils(stakingUtilsAddress)
                .calculateRedeemAmount(
                    fullAmount,
                    v.startTime,
                    maturity,
                    block.timestamp
                );
        }

        if (fullAmount > redeemAmount) {
            fees = toTreasuryFee(
                asset,
                fullAmount - redeemAmount,
                0,
                address(0),
                ProtocolTypes.REWARD_DISTRIBUTION
            );
        }

        return (redeemAmount, fullAmount, fees);
    }

    function createVault(
        address asset,
        uint256 lockDuration,
        uint256 allowStakeTime
    ) external virtual onlyRole(DEFAULT_ADMIN_ROLE) {
        uint256 maturity = ((block.timestamp + lockDuration) /
            MATURITY_GRANULARITY) * MATURITY_GRANULARITY;
        _createVault(asset, maturity, lockDuration, allowStakeTime);
    }

    function _createVault(
        address asset,
        uint256 maturity,
        uint256 lockDuration,
        uint256 allowStakeTime
    ) internal {
        string memory symbol = IERC20Metadata(asset).symbol();
        string memory matStr = IStakingUtils(stakingUtilsAddress).uintToString(
            maturity
        );

        IStakingUtils.Vault storage v = vaults[asset][maturity];
        if (v.initialized) {
            revert VaultExists();
        }

        // 调用工厂部署，不再直接 new
        (address ptAddr, address ytAddr) = IVaultFactory(vaultFactory)
            .deployVaultTokens(symbol, matStr, address(this), maturity);

        ytToAsset[ytAddr] = asset;

        vaults[asset][maturity] = IStakingUtils.Vault({
            startTime: block.timestamp,
            initialized: true,
            asset: asset,
            ptToken: ptAddr,
            ytToken: ytAddr,
            totalStaked: 0,
            totalPTSupply: 0,
            totalYTSupply: 0,
            lockDuration: lockDuration,
            allowStakeTime: allowStakeTime,
            maturity: maturity
        });

        emit VaultCreated(asset, maturity, ptAddr, ytAddr);

        //_addActiveAsset(asset);
        if (!_activeAssetsMap[asset]) {
            _activeAssetsMap[asset] = true;
            _activeAssetsList.push(asset);
        }
        //_addMaturity(maturity);
        if (!_maturitiesMap[maturity]) {
            _maturitiesMap[maturity] = true;
            _maturitiesList.push(maturity);
        }
    }

    function _addRewardToVault(
        address asset,
        uint256 maturity,
        uint256 reward
    ) internal {
        IStakingUtils.Vault storage v = vaults[asset][maturity];

        if (!v.initialized) return;
        if (block.timestamp >= maturity) return; // vault 已过期

        if (reward > 0 && v.totalYTSupply > 0) {
            rewardPerYTStored[maturity][asset] +=
                (reward * 1e18) /
                v.totalYTSupply;
        }
    }

    function _updateRewardForVault(
        address user,
        address asset,
        uint256 maturity
    ) internal {
        IStakingUtils.Vault storage v = vaults[asset][maturity];
        if (!v.initialized) return;

        uint256 ytBal = IERC20Mintable(v.ytToken).balanceOf(user);
        uint256 rpt = rewardPerYTStored[maturity][asset];
        uint256 snap = userRewardPerYTStored[maturity][asset][user];

        if (ytBal > 0 && rpt > snap) {
            uint256 pending = (ytBal * (rpt - snap)) / 1e18;
            accruedRewards[user] += pending;
        }

        userRewardPerYTStored[maturity][asset][user] = rpt;
    }

    function _updateReward(address user) internal {
        UserVaultInfo[] storage vaultsOfUser = _userVaultsList[user];

        for (uint256 i = 0; i < vaultsOfUser.length; i++) {
            _updateRewardForVault(
                user,
                vaultsOfUser[i].asset,
                vaultsOfUser[i].maturity
            );
        }
    }

    /// @notice 应用 veXFY boost
    // function applyVeBoost(
    //     uint256 baseAmount,
    //     address user
    // ) internal view returns (uint256) {
    //     if (veXFY == address(0)) return baseAmount;

    //     uint256 veBal = IERC20(veXFY).balanceOf(user);
    //     uint256 totalVe = IERC20(veXFY).totalSupply();
    //     if (veBal == 0 || totalVe == 0) return baseAmount;

    //     return (baseAmount * (1e18 + ((veBal * 1e18) / totalVe))) / 1e18;
    // }

    function pendingRewards(
        address user
    ) public view virtual returns (uint256) {
        uint256 base = 0;
        UserVaultInfo[] storage vaultsOfUser = _userVaultsList[user];

        for (uint256 i = 0; i < vaultsOfUser.length; i++) {
            address asset = vaultsOfUser[i].asset;
            uint256 maturity = vaultsOfUser[i].maturity;

            IStakingUtils.Vault storage v = vaults[asset][maturity];
            if (!v.initialized) continue;

            uint256 ytBal = IERC20Mintable(v.ytToken).balanceOf(user);
            if (ytBal == 0) continue;

            uint256 rpt = rewardPerYTStored[maturity][asset];
            uint256 snap = userRewardPerYTStored[maturity][asset][user];
            if (rpt > snap) {
                base += IStakingUtils(stakingUtilsAddress)
                    .calculatePendingRewards(ytBal, rpt, snap);
            }
        }

        return accruedRewards[user] + base;
    }

    // --- 内部辅助函数 ---
    function _decodeVaultKey(
        bytes32 vaultKey
    ) internal pure returns (address asset, uint256 maturity) {
        asset = address(uint160(uint256(vaultKey) >> 96));
        maturity = uint256(uint96(uint256(vaultKey)));
    }

    // function updateRewardOnTransfer(
    //     uint256 maturity,
    //     address from,
    //     address to,
    //     uint256
    // ) external virtual {
    //     address asset = ytToAsset[msg.sender];
    //     if (asset == address(0)) revert InvalidYTToken();

    //     IStakingUtils.Vault storage v = vaults[asset][maturity];
    //     if (v.ytToken != msg.sender) revert InvalidYTToken();

    //     if (from != address(0)) {
    //         _updateReward(from);

    //         if (IERC20Mintable(v.ytToken).balanceOf(from) == 0) {
    //             _removeUserVault(from, asset, maturity);
    //         }
    //     }

    //     if (to != address(0)) {
    //         _updateReward(to);
    //         _addUserVault(to, asset, maturity);
    //     }
    // }

    function updateRewardOnTransfer(
        uint256 maturity,
        address from,
        address to,
        uint256
    ) external {
        address asset = ytToAsset[msg.sender];
        if (asset == address(0)) revert InvalidYTToken();

        IStakingUtils.Vault storage v = vaults[asset][maturity];
        if (v.ytToken != msg.sender) revert InvalidYTToken();

        if (from != address(0)) {
            _addUserVault(from, asset, maturity);
            _updateRewardForVault(from, asset, maturity);
        }

        if (to != address(0)) {
            _addUserVault(to, asset, maturity);
            _updateRewardForVault(to, asset, maturity);
            userRewardPerYTStored[maturity][asset][to] = rewardPerYTStored[
                maturity
            ][asset];
        }

        if (
            from != address(0) && IERC20Mintable(v.ytToken).balanceOf(from) == 0
        ) {
            _removeUserVault(from, asset, maturity);
        }
    }

    function getActiveAssets() external view returns (address[] memory) {
        return _activeAssetsList;
    }

    function getActiveMaturities() external view returns (uint256[] memory) {
        return _maturitiesList;
    }

    receive() external payable {}

    //     // 实现 UUPS 升级权限
    function _authorizeUpgrade(
        address
    ) internal override onlyRole(UPGRADER_ROLE) {}

    function claimRewards(
        uint64 chainSelector
    ) external payable virtual nonReentrant {
        _updateReward(msg.sender);
        uint256 amount = accruedRewards[msg.sender];
        if (amount == 0) return;
        accruedRewards[msg.sender] = 0;
        rewardToken.approve(stakeCCIPAddress, amount);
        IStakeingCCIP(stakeCCIPAddress).sendRewards{value: msg.value}(
            msg.sender,
            amount,
            chainSelector
        );
        emit RewardClaimed(msg.sender, chainSelector, amount);
    }

    function claimRewardsFee(
        address user,
        uint64 chainSelector
    ) external view virtual returns (uint256) {
        uint256 amount = pendingRewards(user);
        //uint256 amount = accruedRewards[user];
        if (amount == 0) return 0;
        uint256 fees = IStakeingCCIP(stakeCCIPAddress).sendRewardsFee(
            user,
            amount,
            chainSelector
        );
        return fees;
    }

    // 获取用户在指定资产和到期日的 PT 余额
    function getUserPTBalance(
        address user,
        address asset,
        uint256 maturity
    ) external view returns (uint256) {
        IStakingUtils.Vault storage v = vaults[asset][maturity];
        if (!v.initialized) return 0;
        return IERC20Mintable(v.ptToken).balanceOf(user);
    }

    // 获取用户在指定资产和到期日的 YT 余额
    function getUserYTBalance(
        address user,
        address asset,
        uint256 maturity
    ) external view returns (uint256) {
        IStakingUtils.Vault storage v = vaults[asset][maturity];
        if (!v.initialized) return 0;
        return IERC20Mintable(v.ytToken).balanceOf(user);
    }

    function reportWeightToDistributor(
        uint256 weight,
        uint256 xfyAmount
    ) external payable virtual onlyRole(REPORT_ROLE) {
        //(uint256 weight, uint256 xfyAmount) = _reportWeightToDistributor(0);
        //发送给中心化合约
        rewardToken.approve(stakeCCIPAddress, xfyAmount);
        IStakeingCCIP(stakeCCIPAddress).reportPoolWeight{value: msg.value}(
            weight,
            xfyAmount
        );
    }

    function reportWeightToDistributorFee()
        external
        view
        virtual
        returns (uint256 fee)
    {
        fee = IStakeingCCIP(stakeCCIPAddress).reportPoolWeightFee(100, 100);
    }

    function getTotalWeightInUSD() public view returns (uint256 weight) {
        weight = IStakingUtils(stakingUtilsAddress).getTotalWeightInUSD(
            oracle,
            address(this),
            isFilter
        );
    }

    function getAssetAmount()
        public
        view
        returns (address[] memory, uint256[] memory, uint256[] memory)
    {
        uint256 assetLen = _activeAssetsList.length;
        address[] memory assets = new address[](assetLen);
        uint256[] memory amounts = new uint256[](assetLen);
        uint256[] memory usds = new uint256[](assetLen);

        for (uint256 i = 0; i < assetLen; i++) {
            address asset = _activeAssetsList[i];

            // 获取 aave 的存款利息
            (uint256 balance, uint256 usdValue) = IYieldAdapter(aaveV3)
                .getUnderlyingBalanceAndUsd(asset, address(aaveV3));

            // 提取出利息
            //uint256 fee = balance - totalPrincipalByAsset[asset];
            uint256 fee = balance > totalPrincipalByAsset[asset]
                ? balance - totalPrincipalByAsset[asset]
                : 0;

            assets[i] = asset;
            amounts[i] = fee;
            usds[i] = usdValue;
        }
        return (assets, amounts, usds);
    }

    function getAssetUsd(
        address asset,
        uint256 amount
    ) external view returns (uint256) {
        IOracle oracleContract = IOracle(oracle);
        uint8 tokenDecimals = IERC20Metadata(asset).decimals();
        uint8 feedDecimals = oracleContract.getFeedDecimals(asset);
        uint256 price = oracleContract.getPrice(asset);

        return
            IStakingUtils(stakingUtilsAddress).convertToUsdc(
                amount,
                price,
                tokenDecimals,
                feedDecimals
            );
    }

    function withdrawStep(
        address asset,
        uint256 fee
    ) public virtual onlyRole(REPORT_ROLE) returns (uint256) {
        IYieldAdapter(aaveV3).withdraw(asset, fee, address(this));
        emit WithdrawStepExecuted(asset, fee);
        return fee;
    }

    function swapSmartStep(
        address asset,
        uint256 fee
    ) public virtual onlyRole(REPORT_ROLE) returns (uint256) {
        IERC20(asset).approve(swapExecutor, fee);
        uint256 feeXfy = ISwapExecutor(swapExecutor).swapSmart(
            asset,
            address(rewardToken),
            fee,
            0
        );

        emit SwapSmartStepExecuted(asset, address(rewardToken), fee, feeXfy);

        return feeXfy;
    }

    function swapSmartStepMininum(
        address asset,
        uint256 fee,
        uint256 amountOutMinimum
    ) public virtual onlyRole(REPORT_ROLE) returns (uint256) {
        IERC20(asset).approve(swapExecutor, fee);
        uint256 feeXfy = ISwapExecutor(swapExecutor).swapSmart(
            asset,
            address(rewardToken),
            fee,
            amountOutMinimum
        );

        emit SwapSmartStepExecuted(asset, address(rewardToken), fee, feeXfy);

        return feeXfy;
    }

    function notifyRewardReceived(
        uint256 totalReward
    ) external virtual nonReentrant {
        if (msg.sender != stakeCCIPAddress) revert Unauthorized();
        if (totalReward == 0) return;

        rewardToken.transferFrom(msg.sender, address(this), totalReward);

        (
            address[] memory assets,
            uint256[] memory maturities,
            uint256[] memory weights
        ) = IStakingUtils(stakingUtilsAddress).getAssetMaturityWeights(
                address(this),
                oracle,
                isFilter
            );

        if (assets.length == 0) return;

        // 设定截止时间：今天凌晨 0 点
        uint256 cutOffTime = (block.timestamp / 1 days) * 1 days;

        // 1. 计算有效总权重 (只统计 0 点之前的 Vault)
        uint256 totalWeight = 0;
        for (uint256 i = 0; i < weights.length; i++) {
            if (isFilter) {
                if (maturities[i] < cutOffTime) {
                    totalWeight += weights[i];
                }
            } else {
                totalWeight += weights[i];
            }
        }
        if (totalWeight == 0) return;
        uint256 distributedCount = 0;

        uint256 remaining = totalReward;
        for (uint256 i = 0; i < assets.length; i++) {
            // 过滤逻辑
            if (isFilter && maturities[i] >= cutOffTime) continue;

            // 计算分配份额
            uint256 share = (weights[i] * totalReward) / totalWeight;

            // 只有当有份额时才处理
            if (share > 0) {
                _addRewardToVault(assets[i], maturities[i], share);
                remaining -= share; // 减去已分发的
                distributedCount++;
            }
        }
        if (assets.length > 0) {
            // 2. 将剩余的尾差补偿给最后一个被处理的 Vault
            if (distributedCount > 0 && remaining > 0) {
                // 回溯找到最后一个符合条件的 Vault
                for (int256 i = int256(assets.length - 1); i >= 0; i--) {
                    uint256 idx = uint256(i);
                    if (isFilter && maturities[idx] >= cutOffTime) continue;

                    // 补偿给找到的第一个（从后往前数）有效 Vault
                    _addRewardToVault(assets[idx], maturities[idx], remaining);
                    break;
                }
            }
        }
    }

    function toTreasury(
        address token,
        uint256 fee,
        uint256 amount,
        address referrer,
        uint256 tType,
        uint256 feeValue
    ) internal virtual {
        uint256 usdc_amount = fee;
        IOracle oracleContract = IOracle(oracle);
        // 2. 获取关键精度数据
        uint8 feedDecimals = oracleContract.getFeedDecimals(token);
        uint8 tokenDecimals;

        // 安全获取 Token decimals
        try IERC20Metadata(token).decimals() returns (uint8 dec) {
            tokenDecimals = dec;
        } catch {
            tokenDecimals = 18; // 默认 fallback
        }
        uint256 price = oracleContract.getPrice(token);
        //uint256 usd_val = (amount * price) / 1e8;
        uint256 usd_val = IStakingUtils(stakingUtilsAddress).convertToUsdc(
            amount,
            price,
            tokenDecimals,
            feedDecimals
        );

        address sendToken = usdc;
        if (isTest) {
            sendToken = address(rewardToken);
        }
        if (token != usdc && !isTest) {
            uint256 minOut = 0;
            IERC20(token).approve(swapExecutor, fee);
            usdc_amount = ISwapExecutor(swapExecutor).swapSmart(
                token,
                usdc,
                fee,
                minOut
            );
        }

        IERC20(sendToken).approve(stakeCCIPAddress, usdc_amount);
        IStakeingCCIP(stakeCCIPAddress).deposit{value: feeValue}(
            msg.sender,
            referrer,
            sendToken,
            usdc_amount,
            usd_val,
            tType
        );
    }
}
