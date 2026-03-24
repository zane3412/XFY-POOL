// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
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

interface IRewardDistributor {
    function reportPoolWeight(
        address poolAddress,
        uint256 weight,
        uint256 xfyAmount
    ) external;
    function sendRewards(
        address recipient,
        uint256 amount,
        uint64 targetSelector
    ) external payable;
    function sendRewardsFee(
        address recipient,
        uint256 amount,
        uint64 targetSelector
    ) external returns (uint256);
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

/**
 * @title 奖励接收接口
 * @dev 质押池需要实现此接口以接收来自 RewardDistributor 的奖励
 */
interface IStakeingCCIP {
    /**
     * @notice 接收来自 RewardDistributor 的奖励
     * @param totalReward 总奖励金额
     */
    function notifyRewardReceived(uint256 totalReward) external;
}

contract RewardCCIP is CCIPReceiver, AccessControl {
    IRouterClient public routerClient;

    IERC20 public xfyToken;

    mapping(address => bool) public stakePoolCCIPs;
    mapping(address => address) public stakeCCIPAndPoolAddress;

    address public rewardDistributorAddress;

    address public treasuryAddress;

    uint64 public mainChainSelector;

    uint64 public chainSelector;

    mapping(bytes32 => bool) private s_processedMessages;

    // 映射：源链ID => (源链Token地址 => 目标链Token地址)
    mapping(uint64 => mapping(address => address)) public tokenAddressMap;

    bytes32 public constant REWARD_DISTRIBUTOR =
        keccak256("REWARD_DISTRIBUTOR");
    bytes32 public constant STAKE_POOL = keccak256("STAKE_POOL");

    event MessageReceived(
        bytes32 indexed messageId,
        uint64 sourceChainSelector,
        address sender,
        bytes data
    );
    event InvalidSender(uint64 sourceChainSelector, address sender);
    error ReplayAttempt(bytes32 messageId);
    event stakeCCIPInfo(
        address indexed user,
        address referrer,
        address token,
        uint256 fee,
        uint256 amount,
        uint256 tokenType
    );
    event ReportInfoEvent(
        uint256 mtype,
        address poolAddress,
        uint256 weight,
        uint256 xfyAmount
    );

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
        address _rewardDistributorAddress,
        address _treasuryAddress
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        rewardDistributorAddress = _rewardDistributorAddress;
        treasuryAddress = _treasuryAddress;
    }

    function setTokenAddress(
        uint64 sourceChainSelector,
        address sourceToken,
        address destinationToken
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(sourceToken != address(0), "Invalid source token");
        require(destinationToken != address(0), "Invalid destination token");
        tokenAddressMap[sourceChainSelector][sourceToken] = destinationToken;
    }

    function setRewardDistributorRole(
        address _rewardDistributorRole
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _grantRole(REWARD_DISTRIBUTOR, _rewardDistributorRole);
    }

    function setStakeCCIPAndPoolAddress(
        address poolAddress,
        address stakeCCIPAddress
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        stakeCCIPAndPoolAddress[poolAddress] = stakeCCIPAddress;
    }

    function setStakePoolCCIPs(
        address stakeCCIPAddress
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        stakePoolCCIPs[stakeCCIPAddress] = true;
    }

    function reportPoolWeight(
        address poolAddress,
        uint256 weight,
        uint256 xfyAmount
    ) external {
        require(stakePoolCCIPs[msg.sender] != false, "Pool not authorized");

        //转入代币
        xfyToken.transferFrom(msg.sender, address(this), xfyAmount);
        //授权给分发中心
        xfyToken.approve(rewardDistributorAddress, xfyAmount);
        IRewardDistributor(rewardDistributorAddress).reportPoolWeight(
            poolAddress,
            weight,
            xfyAmount
        );
    }


    function notifyRewardReceived(
        address poolAddress,
        uint64 chainSelector,
        uint256 totalReward
    ) payable external onlyRole(REWARD_DISTRIBUTOR) returns (bytes32 messageId) {
        
        address stakeCCIP = stakeCCIPAndPoolAddress[poolAddress];

        //转代币过来
        xfyToken.transferFrom(msg.sender, address(this), totalReward);

        if (mainChainSelector == chainSelector) {
            // 调用质押池的函数，通知其收到了奖励
            xfyToken.approve(stakeCCIP, totalReward);
            IStakeingCCIP(stakeCCIP).notifyRewardReceived(totalReward);
        } else {
            Client.EVMTokenAmount[] memory evm2AnyMessageToken;
            if (totalReward <= 0) {
                evm2AnyMessageToken = new Client.EVMTokenAmount[](0);
            } else {
                evm2AnyMessageToken = new Client.EVMTokenAmount[](1);
                evm2AnyMessageToken[0] = Client.EVMTokenAmount({
                    token: address(xfyToken),
                    amount: totalReward
                });
            }

            bytes memory data = abi.encode(
                ProtocolTypes.NOTIFY_REWARD_RECEIVED,
                totalReward
            );
            (
                Client.EVM2AnyMessage memory evm2AnyMessage,
                uint256 fees,
                address tokenGas
            ) = builderEvm2AnyMessageAndFees(
                    chainSelector,
                    stakeCCIP,
                    data,
                    1000000,
                    false,
                    evm2AnyMessageToken
                );

            xfyToken.approve(address(routerClient), totalReward);
            messageId = routerClient.ccipSend{value: fees}(
                chainSelector,
                evm2AnyMessage
            );
        }
    }

    function notifyRewardReceivedFee(
        address poolAddress,
        uint64 chainSelector,
        uint256 totalReward
    ) external view returns (uint256 klFee) {
        address stakeCCIP = stakeCCIPAndPoolAddress[poolAddress];
        if (mainChainSelector == chainSelector) {
            klFee = 0;
        } else {
            Client.EVMTokenAmount[]
                memory evm2AnyMessageToken = new Client.EVMTokenAmount[](1);
            evm2AnyMessageToken[0] = Client.EVMTokenAmount({
                token: address(xfyToken),
                amount: totalReward
            });

            bytes memory data = abi.encode(
                ProtocolTypes.NOTIFY_REWARD_RECEIVED,
                totalReward
            );
            (
                Client.EVM2AnyMessage memory evm2AnyMessage,
                uint256 fees,
                address tokenGas
            ) = builderEvm2AnyMessageAndFees(
                    chainSelector,
                    stakeCCIP,
                    data,
                    1000000,
                    false,
                    evm2AnyMessageToken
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

        require(
            stakePoolCCIPs[sourceChainSender] != false,
            "Pool not authorized"
        );

        // --- 安全检查 3: 防重放攻击 ---
        bytes32 messageId = message.messageId;
        if (s_processedMessages[messageId]) {
            revert ReplayAttempt(messageId);
        }
        s_processedMessages[messageId] = true; // 标记为已处理

        uint256 messageType = abi.decode(message.data[:32], (uint256));

        if (messageType == ProtocolTypes.DEPOSIT) {
            //处理金库和推荐人
            (
                uint256 mtype,
                address user,
                address referrer,
                address token,
                uint256 fee,
                uint256 amount,
                uint256 dtype
            ) = abi.decode(
                    message.data,
                    (uint256, address, address, address, uint256, uint256,uint256)
                );

            uint64 sourceChainSelector = message.sourceChainSelector;

            //查找目标链对应的 Token 地址
            address destinationToken = tokenAddressMap[sourceChainSelector][
                token
            ];

            require(destinationToken != address(0), "destinationToken is 0");

            emit stakeCCIPInfo(
                user,
                referrer,
                destinationToken,
                fee,
                amount,
                dtype
            );

            //授权给金库
            IERC20(destinationToken).approve(treasuryAddress, fee);
            ITreasury(treasuryAddress).deposit(
                user,
                referrer,
                destinationToken,
                fee,
                amount,
                dtype
            );
        } else if (messageType == ProtocolTypes.REPORT_POOL_WEIGHT) {
            // 解析 reward 相关数据：(address pool, uint256 amount)
            (
                uint256 mtype,
                address poolAddress,
                uint256 weight,
                uint256 xfyAmount
            ) = abi.decode(message.data, (uint256, address, uint256, uint256));

            emit ReportInfoEvent(mtype, poolAddress, weight, xfyAmount);

            xfyToken.approve(rewardDistributorAddress, xfyAmount);

            IRewardDistributor(rewardDistributorAddress).reportPoolWeight(
                poolAddress,
                weight,
                xfyAmount
            );
        }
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
