// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@uniswap/v3-periphery/contracts/interfaces/ISwapRouter.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IUniswapV3Factory {
    function getPool(
        address tokenA,
        address tokenB,
        uint24 fee
    ) external view returns (address pool);
}


// 完整的 Quoter 接口，确保返回值定义无误
interface IQuoter {
    function quoteExactInput(
        bytes memory path,
        uint256 amountIn
    ) external returns (uint256 amountOut);
}

contract SwapExecutor {
    using SafeERC20 for IERC20;

    ISwapRouter public immutable swapRouter;
    IQuoter public immutable quoter;
    IUniswapV3Factory public immutable factory;

    address[] public bridgeTokens;
    uint24[] public feeTiers = [100, 500, 3000, 10000];
    uint256 public slippageBps = 9200; // 0.95% 滑点容差


    uint256 public constant BPS_DENOMINATOR = 10000;

    constructor(
        ISwapRouter _router,
        IQuoter _quoter,
        IUniswapV3Factory _factory,
        address[] memory _bridges
    ) {
        swapRouter = _router;
        quoter = _quoter;
        factory = _factory;
        bridgeTokens = _bridges;
    }

    function getBestFeeTier(
        address tokenA,
        address tokenB
    ) public view returns (uint24) {
        for (uint256 i = 0; i < feeTiers.length; i++) {
            if (factory.getPool(tokenA, tokenB, feeTiers[i]) != address(0)) {
                return feeTiers[i];
            }
        }
        return 0;
    }

    function swapSmart(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMinimum
    ) external returns (uint256 amountOut) {
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenIn).approve(address(swapRouter), amountIn);

        (
            bytes memory bestFeeTier,
            address mid,
            uint24 fee1,
            uint24 fee2
        ) = probePath(tokenIn, tokenOut);

        //require(bestQuote > 0, "No liquidity");
        //uint256 minOut = (bestQuote * slippageBps) / 100;

        ISwapRouter.ExactInputParams memory params = ISwapRouter
            .ExactInputParams({
                path: bestFeeTier,
                recipient: msg.sender,
                deadline: block.timestamp,
                amountIn: amountIn,
                amountOutMinimum: amountOutMinimum
            });

        // Executes the swap.
        amountOut = swapRouter.exactInput(params);
    }

    /// @notice 返回按当前滑点设置计算后的 minOut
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
        )
    {
        (path, mid, fee1, fee2) = probePath(tokenIn, tokenOut);
        require(path.length > 0, "No path");

        quoteOut = quoter.quoteExactInput(path, amountIn);
        require(quoteOut > 0, "Zero quote");

        minOut = (quoteOut * slippageBps) / BPS_DENOMINATOR;
    }

    /// @notice 探测给定路径的有效性，返回路径数组和每一步的费率
    /// @param tokenIn 起始代币
    /// @param tokenOut 目标代币
    /// @return bestFeeTier 编码后的路径 bytes，如果路径无效则返回空 bytes
    function probePath(
        address tokenIn,
        address tokenOut
    )
        public
        view
        returns (
            bytes memory bestFeeTier,
            address mid,
            uint24 fee1,
            uint24 fee2
        )
    {
        // 1. 尝试直接路径 (tokenIn -> tokenOut)
        uint24 directFee = getBestFeeTier(tokenIn, tokenOut);
        if (directFee > 0) {
            bestFeeTier = abi.encodePacked(tokenIn, directFee, tokenOut);
            return (bestFeeTier, address(0), directFee, 0);
        } else {
            // 2. 尝试两跳路径 (tokenIn -> bridge -> tokenOut)
            for (uint256 i = 0; i < bridgeTokens.length; i++) {
                mid = bridgeTokens[i];
                if (mid == tokenIn || mid == tokenOut) continue;

                fee1 = getBestFeeTier(tokenIn, mid);
                fee2 = getBestFeeTier(mid, tokenOut);

                if (fee1 > 0 && fee2 > 0) {
                    bestFeeTier = abi.encodePacked(
                        tokenIn,
                        fee1,
                        mid,
                        fee2,
                        tokenOut
                    );
                    return (bestFeeTier, mid, fee1, fee2);
                }
            }
        }
        return (bestFeeTier, address(0), 0, 0);
    }
}
