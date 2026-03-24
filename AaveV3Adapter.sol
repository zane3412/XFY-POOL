// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "./IYieldAdapter.sol";

import {
    AccessControlUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {
    UUPSUpgradeable
} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {
    Initializable
} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

// 模拟 Aave V3 Pool 接口
interface IAavePool {
    function supply(
        address asset,
        uint256 amount,
        address onBehalfOf,
        uint16 referralCode
    ) external;
    function withdraw(
        address asset,
        uint256 amount,
        address to
    ) external returns (uint256);
}

interface IOracle {
    function getPrice(address asset) external view returns (uint256 price);
    function getFeedDecimals(address asset) external view returns (uint8);
}

contract AaveV3Adapter is
    IYieldAdapter,
    Initializable,
    AccessControlUpgradeable,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;

    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    bytes32 public constant STAKE_ROLE = keccak256("STAKE_ROLE");

    event FundWithdrawn(
        address indexed token,
        uint256 amount,
        address indexed to,
        string purpose
    );

    address public aavePool;

    address public oracle;

    mapping(address => bool) public noAavePoolList;

    mapping(address => address) public aaveAtokens;

    address public stakePoolAddress;

    function initialize(
        address _defaultAdmin,
        address _aavePool
    ) public virtual initializer {
        aavePool = _aavePool;
        _grantRole(DEFAULT_ADMIN_ROLE, _defaultAdmin);
    }

    function setOracle(address _oracle) external onlyRole(DEFAULT_ADMIN_ROLE) {
        oracle = _oracle;
    }

    function setStakePoolAddress(
        address _stakePoolAddress
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        stakePoolAddress = _stakePoolAddress;
    }

    function setStakeRole(
        address _stakeAddress
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _grantRole(STAKE_ROLE, _stakeAddress);
    }

    function setNoAavePoolToken(
        address token,
        bool enabled
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        noAavePoolList[token] = enabled;
    }

    function setAaveAtoken(
        address token,
        address atoken
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        aaveAtokens[token] = atoken;
    }

    /**
     * @notice 将资产存入 Aave 赚取利息
     */
    function deposit(address asset, uint256 amount) external virtual override {
        require(asset != address(0), "invalid asset");
        require(amount > 0, "invalid amount");
        IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);
        // 如果该资产不走 Aave，就只留在当前合约
        if (noAavePoolList[asset]) {
            return;
        }

        IERC20(asset).forceApprove(aavePool, amount);
        IAavePool(aavePool).supply(asset, amount, address(this), 0);
    }

    /**
     * @notice 从 Aave 提取资产
     */
    function withdraw(
        address asset,
        uint256 amount,
        address to
    ) external virtual override onlyRole(STAKE_ROLE) {
        // 只有质押池合约可以调用
        require(msg.sender == stakePoolAddress, "not allowed");

        // 如果该资产不走 Aave，直接从合约余额转出
        if (noAavePoolList[asset]) {
            IERC20(asset).safeTransfer(to, amount);
            return;
        }

        IAavePool(aavePool).withdraw(asset, amount, to);
    }

    /**
     * @notice 查询合约在 Aave 中的总余额（包含本金+利息）
     */
    function getUnderlyingBalance(
        address asset,
        address account
    ) external view virtual override returns (uint256) {
        // 在 Aave 中，余额通常通过 aToken.balanceOf(account) 查询
        if (noAavePoolList[asset]) {
            return IERC20(asset).balanceOf(account);
        }
        // 这里为了兼容测试，返回该合约在 Aave 模拟器中的数值
        address atoken = aaveAtokens[asset];
        return IERC20(atoken).balanceOf(account);
    }

    function getUnderlyingBalanceAndUsd(
        address asset,
        address account
    ) external view virtual override returns (uint256, uint256) {
        // 在 Aave 中，余额通常通过 aToken.balanceOf(account) 查询
        uint256 balance;
        uint8 tokenDecimals;
        if (noAavePoolList[asset]) {
            balance = IERC20(asset).balanceOf(account);
            tokenDecimals = IERC20Metadata(asset).decimals();
        } else {
            address atoken = aaveAtokens[asset];
            balance = IERC20(atoken).balanceOf(account);
            tokenDecimals = IERC20Metadata(atoken).decimals();
        }
        // 这里为了兼容测试，返回该合约在 Aave 模拟器中的数值
        //address atoken = aaveAtokens[asset];
        //uint256 balance = IERC20(atoken).balanceOf(account);
        //uint8 tokenDecimals = IERC20Metadata(atoken).decimals();
        uint256 price = IOracle(oracle).getPrice(asset);
        uint8 priceDecimals = IOracle(oracle).getFeedDecimals(asset);

        uint256 usdValue = Math.mulDiv(balance, price, 10 ** (tokenDecimals));

        return (balance, usdValue);
    }

    /**
     * @notice 提取资金用于生态合作、安全审计、流动性激励等
     * @param token 要提取的代币地址（address(0) 表示 ETH）
     * @param amount 提取数量
     * @param to 收款方地址
     * @param purpose 用途说明（链上留痕）
     */
    function adminWithdraw(
        address token,
        uint256 amount,
        address to,
        string calldata purpose
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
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

    function _authorizeUpgrade(
        address newImplementation
    ) internal virtual override onlyRole(UPGRADER_ROLE) {}
}
