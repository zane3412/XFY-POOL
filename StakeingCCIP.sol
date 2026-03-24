// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {CCIPReceiver} from "../base/CCIPReceiver.sol";
import {
    IRouterClient
} from "@chainlink/contracts-ccip/contracts/interfaces/IRouterClient.sol";
import {Client} from "@chainlink/contracts-ccip/contracts/libraries/Client.sol";
import {
    IAny2EVMMessageReceiver
} from "@chainlink/contracts-ccip/contracts/interfaces/IAny2EVMMessageReceiver.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import "./ProtocolTypes.sol";

interface IRewardCCIP {
    function reportPoolWeight(
        address poolAddress,
        uint256 weight,
        uint256 xfyAmount
    ) external;

}

interface IStakingPool1 {
    /**
     * @notice 接收来自 RewardDistributor 的奖励
     * @param totalReward 总奖励金额
     */
    function notifyRewardReceived(uint256 totalReward) external;
}

interface ITreasury {

    function deposit(
        address user,
        address referrer,
        address token,
        uint256 fee,
        uint256 amount,
        uint256 tokenType
    ) external;
}

contract StakeingCCIP is CCIPReceiver, AccessControl {
    bytes32 public constant STAKE_POOL = keccak256("STAKE_POOL");

    error ReplayAttempt(bytes32 messageId);

    IRouterClient public routerClient;

    IERC20 public xfyToken;

    address public rewardCCIP;

    address public stakeingTokenAddress;

    address public treasuryAddress;

    uint64 public mainChainSelector;

    uint64 public chainSelector;

    mapping(bytes32 => bool) private s_processedMessages;

    constructor(
        address _router,
        address _defaultAdmin,
        uint64 _mainChainSelector,
        uint64 _chainSelector
    ) {
        routerClient = IRouterClient(_router);
        mainChainSelector = _mainChainSelector;
        chainSelector = _chainSelector;
        __CCIPReceiver_init(_router);
        _grantRole(DEFAULT_ADMIN_ROLE, _defaultAdmin);
    }

    function setXfyToken(
        address _xfyToken
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        xfyToken = IERC20(_xfyToken);
    }

    function setConfig(
        address _rewardCCIP,
        address _treasuryAddress
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        rewardCCIP = _rewardCCIP;
        treasuryAddress = _treasuryAddress;
    }

    function setStakePoolRole(
        address _stakeingTokenAddress
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        stakeingTokenAddress = _stakeingTokenAddress;
        _grantRole(STAKE_POOL, _stakeingTokenAddress);
    }

    function reportPoolWeightTest(
        uint256 weight,
        uint256 xfyAmount
    ) public payable {
        bytes memory data = abi.encode(
            ProtocolTypes.ProtocolAction.REPORT_POOL_WEIGHT,
            stakeingTokenAddress,
            weight,
            xfyAmount
        );
        Client.EVMTokenAmount[]
            memory evm2AnyMessageToken = new Client.EVMTokenAmount[](1);
        evm2AnyMessageToken[0] = Client.EVMTokenAmount({
            token: address(xfyToken),
            amount: xfyAmount
        });
        //表示需要跨链
        (
            Client.EVM2AnyMessage memory evm2AnyMessage,
            uint256 fees,
            address tokenGas
        ) = builderEvm2AnyMessageAndFees(
                mainChainSelector,
                rewardCCIP,
                data,
                1000000,
                false,
                evm2AnyMessageToken
            );

        xfyToken.approve(address(routerClient), xfyAmount);
        routerClient.ccipSend{value: fees}(mainChainSelector, evm2AnyMessage);
    }

    /**
        上报权重
     */
    function reportPoolWeight(
        uint256 weight,
        uint256 xfyAmount
    ) external payable onlyRole(STAKE_POOL) {
        //转到该合约
        xfyToken.transferFrom(msg.sender, address(this), xfyAmount);
        //表示在本链
        if (mainChainSelector == chainSelector) {
            xfyToken.approve(rewardCCIP, xfyAmount);
            IRewardCCIP(rewardCCIP).reportPoolWeight(
                stakeingTokenAddress,
                weight,
                xfyAmount
            );
        } else {
            bytes memory data = abi.encode(
                ProtocolTypes.REPORT_POOL_WEIGHT,
                stakeingTokenAddress,
                weight,
                xfyAmount
            );
            Client.EVMTokenAmount[] memory evm2AnyMessageToken;
            if (xfyAmount <= 0) {
                evm2AnyMessageToken = new Client.EVMTokenAmount[](0);
            } else {
                evm2AnyMessageToken = new Client.EVMTokenAmount[](1);
                evm2AnyMessageToken[0] = Client.EVMTokenAmount({
                    token: address(xfyToken),
                    amount: xfyAmount
                });
            }

            //表示需要跨链
            (
                Client.EVM2AnyMessage memory evm2AnyMessage,
                uint256 fees,
                address tokenGas
            ) = builderEvm2AnyMessageAndFees(
                    mainChainSelector,
                    rewardCCIP,
                    data,
                    1000000,
                    false,
                    evm2AnyMessageToken
                );

            xfyToken.approve(address(routerClient), xfyAmount);
            routerClient.ccipSend{value: fees}(
                mainChainSelector,
                evm2AnyMessage
            );
        }
    }

    function reportPoolWeightFee(
        uint256 weight,
        uint256 xfyAmount
    ) external view onlyRole(STAKE_POOL) returns (uint256) {
        //转到该合约
        //xfyToken.transferFrom(msg.sender, address(this), xfyAmount);
        //表示在本链
        if (mainChainSelector == chainSelector) {
            return 0;
        } else {
            bytes memory data = abi.encode(
                ProtocolTypes.REPORT_POOL_WEIGHT,
                stakeingTokenAddress,
                weight,
                xfyAmount
            );
            Client.EVMTokenAmount[]
                memory evm2AnyMessageToken = new Client.EVMTokenAmount[](1);
            evm2AnyMessageToken[0] = Client.EVMTokenAmount({
                token: address(xfyToken),
                amount: xfyAmount
            });
            //表示需要跨链
            (
                Client.EVM2AnyMessage memory evm2AnyMessage,
                uint256 fees,
                address tokenGas
            ) = builderEvm2AnyMessageAndFees(
                    mainChainSelector,
                    rewardCCIP,
                    data,
                    1000000,
                    false,
                    evm2AnyMessageToken
                );

            fees = (fees * 130) / 100;

            return fees;
        }
    }

    /**
        发送奖励
     */
    function sendRewards(
        address recipient,
        uint256 amount,
        uint64 targetSelector
    ) external payable onlyRole(STAKE_POOL) returns (bytes32 messageId) {
        xfyToken.transferFrom(msg.sender, address(this), amount);
        if (mainChainSelector == chainSelector && mainChainSelector == targetSelector) {
            //直接发放
            xfyToken.transfer(recipient, amount);
        } else {
            //跨链发放
            Client.EVMTokenAmount[]
                memory evm2AnyMessageToken = new Client.EVMTokenAmount[](1);
            evm2AnyMessageToken[0] = Client.EVMTokenAmount({
                token: address(xfyToken),
                amount: amount
            });

            (
                Client.EVM2AnyMessage memory evm2AnyMessage,
                uint256 fees,
                address tokenGas
            ) = builderEvm2AnyMessageAndFees(
                    targetSelector,
                    recipient,
                    "",
                    0,
                    false,
                    evm2AnyMessageToken
                );

            xfyToken.approve(address(routerClient), amount);
            messageId = routerClient.ccipSend{value: fees}(
                targetSelector,
                evm2AnyMessage
            );
        }
    }

    function sendRewardsFee(
        address recipient,
        uint256 amount,
        uint64 targetSelector
    ) external view returns (uint256 klFee) {
        if (mainChainSelector == targetSelector && mainChainSelector == targetSelector) {
            klFee = 0;
        } else {
            Client.EVMTokenAmount[]
                memory evm2AnyMessageToken = new Client.EVMTokenAmount[](1);
            evm2AnyMessageToken[0] = Client.EVMTokenAmount({
                token: address(xfyToken),
                amount: amount
            });

            (
                Client.EVM2AnyMessage memory evm2AnyMessage,
                uint256 fees,
                address tokenGas
            ) = builderEvm2AnyMessageAndFees(
                    targetSelector,
                    recipient,
                    "",
                    0,
                    false,
                    evm2AnyMessageToken
                );

            klFee = (fees * 130) / 100;
        }
    }

    /**
        发送金库
     */
    function deposit(
        address user,
        address referrer,
        address token,
        uint256 fee,
        uint256 amount,
        uint256 tokenType
    ) external payable onlyRole(STAKE_POOL) returns (bytes32 messageId) {
        IERC20(token).transferFrom(msg.sender, address(this), fee);

        if (mainChainSelector == chainSelector) {
            IERC20(token).approve(treasuryAddress, fee);
            ITreasury(treasuryAddress).deposit(
                user,
                referrer,
                token,
                fee,
                amount,
                tokenType
            );
        } else {
            Client.EVMTokenAmount[]
                memory evm2AnyMessageToken = new Client.EVMTokenAmount[](1);
            evm2AnyMessageToken[0] = Client.EVMTokenAmount({
                token: token,
                amount: fee
            });

            bytes memory data = abi.encode(
                ProtocolTypes.DEPOSIT,
                user,
                referrer,
                token,
                fee,
                amount
            );
            (
                Client.EVM2AnyMessage memory evm2AnyMessage,
                uint256 fees,
                address tokenGas
            ) = builderEvm2AnyMessageAndFees(
                    mainChainSelector,
                    rewardCCIP,
                    data,
                    1000000,
                    false,
                    evm2AnyMessageToken
                );

            IERC20(token).approve(address(routerClient), fee);
            messageId = routerClient.ccipSend{value: fees}(
                mainChainSelector,
                evm2AnyMessage
            );
        }
    }

    function depositFee(
        address user,
        address referrer,
        address token,
        uint256 fee,
        uint256 amount,
        uint256 tokenType
    ) external view onlyRole(STAKE_POOL) returns (uint256 klFee) {
       
        if (mainChainSelector == chainSelector) {
            klFee = 0;
        } else {
            Client.EVMTokenAmount[]
                memory evm2AnyMessage = new Client.EVMTokenAmount[](1);
            evm2AnyMessage[0] = Client.EVMTokenAmount({
                token: address(token),
                amount: fee
            });

            bytes memory data = abi.encode(
                ProtocolTypes.DEPOSIT,
                user,
                referrer,
                token,
                fee,
                amount,
                tokenType
            );
            (, uint256 fees, address tokenGas) = builderEvm2AnyMessageAndFees(
                mainChainSelector,
                rewardCCIP,
                data,
                1000000,
                false,
                evm2AnyMessage
            );

            klFee = fees;
        }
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
    ) internal virtual override {
        address sourceChainSender = abi.decode(message.sender, (address));

        require(sourceChainSender == rewardCCIP, "not rewardCCIP");

        uint256 messageType = abi.decode(message.data[:32], (uint256));

        // --- 安全检查 3: 防重放攻击 ---
        bytes32 messageId = message.messageId;
        if (s_processedMessages[messageId]) {
            revert ReplayAttempt(messageId);
        }
        s_processedMessages[messageId] = true; // 标记为已处理

        if (messageType == ProtocolTypes.NOTIFY_REWARD_RECEIVED) {
            // 解析 reward 相关数据：(address pool, uint256 amount)
            (uint256 mType,uint256 xfyAmount) = abi.decode(message.data, (uint256,uint256));
            xfyToken.approve(stakeingTokenAddress, xfyAmount);
            IStakingPool1(stakeingTokenAddress).notifyRewardReceived(xfyAmount);
        }
    }

    function notifyRewardReceived(uint256 totalReward) external {
        require(rewardCCIP == msg.sender, "not rewardCCIP");

        xfyToken.transferFrom(msg.sender, address(this), totalReward);
        xfyToken.approve(stakeingTokenAddress, totalReward);
        IStakingPool1(stakeingTokenAddress).notifyRewardReceived(totalReward);
    }

    /**
     * @notice 提取多余代币（安全兜底）
     */
    function recoverToken(
        IERC20 token,
        address recipient
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        token.transfer(recipient, token.balanceOf(address(this)));
    }

    function supportsInterface(
        bytes4 interfaceId
    ) public view virtual override(AccessControl, CCIPReceiver) returns (bool) {
        return
            interfaceId == type(IAny2EVMMessageReceiver).interfaceId ||
            AccessControl.supportsInterface(interfaceId) ||
            CCIPReceiver.supportsInterface(interfaceId);
    }

    receive() external payable {}
}
