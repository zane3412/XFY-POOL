// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    AggregatorV3Interface
} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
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

interface IOracle {
    function getPrice(address asset) external view returns (uint256);
}

interface IERC20Metadata {
    function decimals() external view returns (uint8);
}

interface IUniswapV3Pool {
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        );

    function token0() external view returns (address);
    function token1() external view returns (address);
}

contract ChainlinkOracle is
    Initializable,
    IOracle,
    AccessControlUpgradeable,
    UUPSUpgradeable
{
    mapping(address => address) public feedMap; // asset => chainlink feed

    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    uint256 private constant TARGET_DECIMALS = 1e8;
    uint256 private constant Q192 = 2 ** 192;

    struct UniSource {
        address pool; // Uniswap V3 pool
        address quoteToken; // USDC / USDT / WETH ...
        address quoteUsdFeed; // 如果 quoteToken 不是 USD 稳定币，需要配置它的 USD feed，比如 ETH/USD
        bool quoteIsUsdStable; // quoteToken 是否可视为 USD 稳定币
    }

    mapping(address => UniSource) public uniSourceMap;

    event FeedSet(address indexed asset, address indexed feed);
    event UniSourceSet(
        address indexed asset,
        address indexed pool,
        address indexed quoteToken,
        address quoteUsdFeed,
        bool quoteIsUsdStable
    );

    function initialize(address _defaultAdmin) public virtual initializer {
        __AccessControl_init();

        _grantRole(DEFAULT_ADMIN_ROLE, _defaultAdmin);
        _grantRole(UPGRADER_ROLE, _defaultAdmin);
    }

    function setFeed(
        address asset,
        address feed
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        feedMap[asset] = feed;
        emit FeedSet(asset, feed);
    }

    function setUniSource(
        address asset,
        address pool,
        address quoteToken,
        address quoteUsdFeed,
        bool quoteIsUsdStable
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        uniSourceMap[asset] = UniSource({
            pool: pool,
            quoteToken: quoteToken,
            quoteUsdFeed: quoteUsdFeed,
            quoteIsUsdStable: quoteIsUsdStable
        });

        emit UniSourceSet(
            asset,
            pool,
            quoteToken,
            quoteUsdFeed,
            quoteIsUsdStable
        );
    }

    /// @notice 返回 asset 的 USD 价格，统一缩放到 1e8
    function getPrice(address asset) external view returns (uint256) {
        address feed = feedMap[asset];

        // 1. 优先 Chainlink
        if (feed != address(0)) {
            return _getChainlinkPrice1e8(feed);
        }

        // 2. fallback 到 Uniswap V3
        UniSource memory s = uniSourceMap[asset];
        require(s.pool != address(0), "Oracle: no feed or uni source");

        uint256 assetQuotePrice1e8 = _getUniV3Price1e8(
            asset,
            s.pool,
            s.quoteToken
        );

        // 2.1 quoteToken 是稳定币，则 assetQuotePrice 就已经可以视为 USD price
        if (s.quoteIsUsdStable) {
            return assetQuotePrice1e8;
        }

        // 2.2 quoteToken 不是稳定币，则再乘一个 quote/USD
        require(s.quoteUsdFeed != address(0), "Oracle: quote usd feed not set");

        uint256 quoteUsdPrice1e8 = _getChainlinkPrice1e8(s.quoteUsdFeed);

        // asset/USD = (asset/quote) * (quote/USD)
        return (assetQuotePrice1e8 * quoteUsdPrice1e8) / TARGET_DECIMALS;
    }

    function getFeedDecimals(address asset) external view returns (uint8) {
        address feed = feedMap[asset];

        // 1. Chainlink feed
        if (feed != address(0)) {
            return AggregatorV3Interface(feed).decimals();
        }

        // 2. Uniswap fallback
        UniSource memory s = uniSourceMap[asset];
        if (s.pool != address(0)) {
            // 因为 getPrice() 里已经把 Uniswap 价格统一换算成 1e8
            return 8;
        }

        revert("Oracle: no feed or uni source");
    }

    function _getChainlinkPrice1e8(
        address feed
    ) internal view returns (uint256) {
        (, int256 answer, , , ) = AggregatorV3Interface(feed).latestRoundData();
        require(answer > 0, "Oracle: invalid chainlink price");

        uint8 dec = AggregatorV3Interface(feed).decimals();
        uint256 price = uint256(answer);

        if (dec == 8) return price;
        if (dec > 8) return price / (10 ** (dec - 8));
        return price * (10 ** (8 - dec));
    }

    /// @notice 返回 asset / quoteToken 的价格，统一缩放到 1e8
    /// 例如：
    /// - 如果 pool 是 TOKEN/USDC，返回 1 TOKEN = ? USDC，结果 1e8
    /// - 如果 pool 是 TOKEN/WETH，返回 1 TOKEN = ? WETH，结果 1e8
    //uint256 constant TARGET_DECIMALS = 1e8;
    //uint256 constant Q192 = 2 ** 192;
    uint256 constant Q128 = 2 ** 128;

    function _getUniV3Price1e8(
        address asset,
        address pool,
        address quoteToken
    ) internal view returns (uint256) {
        IUniswapV3Pool p = IUniswapV3Pool(pool);

        address token0 = p.token0();
        address token1 = p.token1();

        require(
            (asset == token0 && quoteToken == token1) ||
                (asset == token1 && quoteToken == token0),
            "Oracle: invalid pool pair"
        );

        (uint160 sqrtPriceX96, , , , , , ) = p.slot0();
        require(sqrtPriceX96 > 0, "Oracle: invalid uni price");

        uint256 baseAmount = 10 ** uint256(IERC20Metadata(asset).decimals());
        uint8 quoteDecimals = IERC20Metadata(quoteToken).decimals();

        uint256 quoteAmount; // quoteToken 的最小单位数量，对应 1 whole asset

        // 参考 Uniswap V3 OracleLibrary 的安全写法
        if (sqrtPriceX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);

            if (asset == token0) {
                // token1 per token0
                quoteAmount = Math.mulDiv(ratioX192, baseAmount, Q192);
            } else {
                // token0 per token1
                quoteAmount = Math.mulDiv(Q192, baseAmount, ratioX192);
            }
        } else {
            // 避免 sqrtPriceX96^2 直接溢出
            uint256 ratioX128 = Math.mulDiv(
                uint256(sqrtPriceX96),
                uint256(sqrtPriceX96),
                2 ** 64
            );

            if (asset == token0) {
                // token1 per token0
                quoteAmount = Math.mulDiv(ratioX128, baseAmount, Q128);
            } else {
                // token0 per token1
                quoteAmount = Math.mulDiv(Q128, baseAmount, ratioX128);
            }
        }

        // 把 quoteToken 最小单位价格换成 1e8 精度价格
        if (quoteDecimals == 8) {
            return quoteAmount;
        } else if (quoteDecimals > 8) {
            return quoteAmount / (10 ** uint256(quoteDecimals - 8));
        } else {
            return quoteAmount * (10 ** uint256(8 - quoteDecimals));
        }
    }
    // function _getUniV3Price1e8(
    //     address asset,
    //     address pool,
    //     address quoteToken
    // ) internal view returns (uint256) {
    //     IUniswapV3Pool p = IUniswapV3Pool(pool);

    //     address token0 = p.token0();
    //     address token1 = p.token1();

    //     require(
    //         (asset == token0 || asset == token1) &&
    //             (quoteToken == token0 || quoteToken == token1) &&
    //             asset != quoteToken,
    //         "Oracle: invalid pool pair"
    //     );

    //     (uint160 sqrtPriceX96, , , , , , ) = p.slot0();
    //     require(sqrtPriceX96 > 0, "Oracle: invalid uni price");

    //     uint8 assetDec = IERC20Metadata(asset).decimals();
    //     uint8 quoteDec = IERC20Metadata(quoteToken).decimals();

    //     uint256 sqrtP = uint256(sqrtPriceX96);
    //     uint256 ratioX192 = sqrtP * sqrtP;

    //     if (asset == token0 && quoteToken == token1) {
    //         // token1 per token0
    //         return
    //             (ratioX192 * (10 ** assetDec) * TARGET_DECIMALS) /
    //             Q192 /
    //             (10 ** quoteDec);
    //     } else {
    //         // token0 per token1 = inverse
    //         return
    //             (Q192 * (10 ** assetDec) * TARGET_DECIMALS) /
    //             ratioX192 /
    //             (10 ** quoteDec);
    //     }
    // }

    function _authorizeUpgrade(
        address newImplementation
    ) internal virtual override onlyRole(UPGRADER_ROLE) {}
}
