// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "./PTToken.sol";
import "./YTToken.sol";
import "./SwapExecutor.sol";

interface IOracle {
    function getPrice(address asset) external view returns (uint256 price);
    function getFeedDecimals(address asset) external view returns (uint8);
}

interface IStakingPool2 {
    function vaults(
        address asset,
        uint256 maturity
    )
        external
        view
        returns (
            uint256 startTime, // 必须与 struct 顺序 1 对齐
            bool initialized, // 2
            address _asset, // 3
            address ptToken, // 4 (地址类型)
            address ytToken, // 5 (地址类型)
            uint256 totalStaked, // 6
            uint256 totalPTSupply, // 7
            uint256 totalYTSupply, // 8
            uint256 lockDuration, // 9
            uint256 allowStakeTime,
            uint256 maturity1
        );

    // 匹配 mapping(address => bool) public _activeAssetsMap;
    function _activeAssetsMap(address asset) external view returns (bool);

    // 匹配 mapping(uint256 => bool) public _maturitiesMap;
    function _maturitiesMap(uint256 maturity) external view returns (bool);
    function getActiveAssets() external view returns (address[] memory);
    function getActiveMaturities() external view returns (uint256[] memory);
}

contract StakingUtils {
    uint8 constant USDC_DECIMALS = 6;

    struct Vault {
        uint256 startTime;
        bool initialized;
        address asset;
        PTToken ptToken;
        YTToken ytToken;
        uint256 totalStaked;
        uint256 totalPTSupply;
        uint256 totalYTSupply;
        uint256 lockDuration;
        uint256 allowStakeTime;
        uint256 maturity;
    }

    /// @notice 将 token 金额换算为 USDC
    function convertToUsdc(
        uint256 amount,
        uint256 price,
        uint8 tokenDecimals,
        uint8 feedDecimals
    ) external pure returns (uint256) {
        int256 exponent = int256(uint256(USDC_DECIMALS)) -
            int256(uint256(tokenDecimals)) -
            int256(uint256(feedDecimals));
        uint256 numerator = amount * price;
        return
            exponent >= 0
                ? numerator * (10 ** uint256(exponent))
                : numerator / (10 ** uint256(-exponent));
    }

    /// @notice uint -> string
    function uintToString(uint256 value) external pure returns (string memory) {
        if (value == 0) return "0";
        uint256 temp = value;
        uint256 digits;
        while (temp != 0) {
            digits++;
            temp /= 10;
        }
        bytes memory buffer = new bytes(digits);
        while (value != 0) {
            digits -= 1;
            buffer[digits] = bytes1(uint8(48 + uint256(value % 10)));
            value /= 10;
        }
        return string(buffer);
    }

    function getAssetMaturityWeights(
        address pool,
        address oracle,
        bool isFilter // 新增：是否开启 0 点过滤
    )
        external
        view
        returns (
            address[] memory assets,
            uint256[] memory maturities,
            uint256[] memory weights
        )
    {
        IStakingPool2 stakingPool = IStakingPool2(pool);
        address[] memory _activeAssetsList = stakingPool.getActiveAssets();
        uint256[] memory _maturitiesList = stakingPool.getActiveMaturities();
        uint256 assetLen = _activeAssetsList.length;
        uint256 matLen = _maturitiesList.length;
        uint256 count = 0;

        uint256 cutOffTime = (block.timestamp / 1 days) * 1 days;

        // First pass: count valid vaults
        for (uint256 i = 0; i < assetLen; i++) {
            address asset = _activeAssetsList[i];
            if (!stakingPool._activeAssetsMap(asset)) continue;

            for (uint256 j = 0; j < matLen; j++) {
                uint256 maturity = _maturitiesList[j];
                if (!stakingPool._maturitiesMap(maturity)) continue;
                (
                    uint256 _startTime,
                    bool isInit,
                    address _asset,
                    address _pt,
                    address _yt,
                    uint256 staked,
                    uint256 _totalPT,
                    uint256 _totalYT,
                    uint256 duration,
                    uint256 allowStakeTime,
                    uint256 maturity1
                ) = IStakingPool2(pool).vaults(asset, maturity);
                if (isInit) {
                    if(isFilter && _startTime >= cutOffTime){
                        continue;
                    }
                    count++;
                }
            }
        }

        if (count == 0) {
            return (new address[](0), new uint256[](0), new uint256[](0));
        }

        assets = new address[](count);
        maturities = new uint256[](count);
        weights = new uint256[](count);
        uint256 idx = 0;

        for (uint256 i = 0; i < assetLen; i++) {
            address asset = _activeAssetsList[i];
            if (!stakingPool._activeAssetsMap(asset)) continue;

            for (uint256 j = 0; j < matLen; j++) {
                uint256 maturity = _maturitiesList[j];
                if (!stakingPool._maturitiesMap(maturity)) continue;

                (
                    uint256 startTime, // 1 (必须接收或占位)
                    bool isInit, // 2 (对应 struct 中的 initialized)
                    address assetAddr, // 3 (对应 struct 中的 asset)
                    address ptTokenAddr, // 4 (对应 struct 中的 ptToken)
                    address ytTokenAddr, // 5 (对应 struct 中的 ytToken)
                    uint256 staked, // 6 (对应 struct 中的 totalStaked)
                    uint256 totalPT, // 7 (对应 struct 中的 totalPTSupply)
                    uint256 totalYT, // 8 (对应 struct 中的 totalYTSupply)
                    uint256 lockDuration, // 9 (对应 struct 中的 lockDuration)
                    uint256 allowStakeTime,
                    uint256 maturity1
                ) = stakingPool.vaults(asset, maturity); // ytToken (最后一位不需要逗号，直接结束)
                if (isInit && block.timestamp < maturity) {
                    if(isFilter && startTime >= cutOffTime){
                        continue;
                    }
                    uint256 price = IOracle(oracle).getPrice(asset);
                    if (price > 0) {
                        uint8 assetDecimals = IERC20Metadata(asset).decimals();
                        uint256 usdValue = (staked * price * 1e10) /
                            (10 ** assetDecimals);
                        weights[idx] = usdValue * (lockDuration / 1 days);
                        assets[idx] = asset;
                        maturities[idx] = maturity;
                        idx++;
                    }
                }
            }
        }
    }

    function getTotalWeightInUSD(
        address oracle,
        address pool,
        bool isFilter // 新增：是否开启 0 点过滤
    ) external view returns (uint256 totalWeightUSD) {
        IStakingPool2 stakingPool = IStakingPool2(pool);
        address[] memory _activeAssetsList = stakingPool.getActiveAssets();
        uint256[] memory _maturitiesList = stakingPool.getActiveMaturities();
        uint256 assetLen = _activeAssetsList.length;
        uint256 matLen = _maturitiesList.length;

        uint256 cutOffTime = (block.timestamp / 1 days) * 1 days;

        for (uint256 i = 0; i < assetLen; i++) {
            address asset = _activeAssetsList[i];
            uint256 price = IOracle(oracle).getPrice(asset);

            for (uint256 j = 0; j < matLen; j++) {
                uint256 maturity = _maturitiesList[j];
                (
                    uint256 _startTime, // 1: 必须先接收，即使不用
                    bool isInit, // 2: 对应 initialized
                    address _asset, // 3: 对应 asset
                    address _pt, // 4: 对应 ptToken
                    address _yt, // 5: 对应 ytToken
                    uint256 staked, // 6: 对应 totalStaked
                    uint256 _totalPT, // 7: 对应 totalPTSupply
                    uint256 _totalYT, // 8: 对应 totalYTSupply
                    uint256 lockDuration, // 9: 对应 lockDuration
                    uint256 allowStakeTime,
                    uint256 maturity1
                ) = stakingPool.vaults(asset, maturity);
                if (isInit) {
                    if (isFilter && maturity >= cutOffTime) {
                        continue;
                    }
                    uint8 dec = IERC20Metadata(asset).decimals();
                    // totalStaked * price / 10^dec → 再乘 1e10 做精度调整
                    uint256 usdValue = (staked * price * 1e10) / (10 ** dec);
                    totalWeightUSD += usdValue * (lockDuration / 1 days);
                }
            }
        }
    }

    // 在 StakingUtils.sol 中添加
    /**
     * @notice 计算提前提取的线性罚金
     * @param fullAmount 总金额 (包含本金和利息份额)
     * @param startTime 质押开始时间
     * @param maturity 到期时间
     * @param currentTime 当前区块时间 (block.timestamp)
     * @return redeemAmount 扣除罚金后的金额
     * @return penaltyAmount 罚金金额
     */
    function calculateRedeemAmount(
        uint256 fullAmount,
        uint256 startTime,
        uint256 maturity,
        uint256 currentTime
    ) external pure returns (uint256 redeemAmount, uint256 penaltyAmount) {
        if (currentTime >= maturity) {
            return (fullAmount, 0);
        }

        uint256 totalDuration = maturity - startTime;
        if (totalDuration == 0) totalDuration = 1;

        // 1. 计算剩余时间
        uint256 timeRemaining = maturity - currentTime;

        // 2. 计算当前罚金比例 (最大 30% = 3000 BPS)
        uint256 maxPenaltyBps = 3000;
        uint256 currentPenaltyBps = (maxPenaltyBps * timeRemaining) /
            totalDuration;

        // 3. 计算罚金
        penaltyAmount = (fullAmount * currentPenaltyBps) / 10000;
        redeemAmount = fullAmount - penaltyAmount;
    }

    // StakingUtils.sol 中
    function calculatePendingRewards(
        uint256 ytBal,
        uint256 rpt,
        uint256 snap
    ) external pure returns (uint256) {
        if (ytBal == 0 || rpt <= snap) return 0;
        return (ytBal * (rpt - snap)) / 1e18;
    }
}
