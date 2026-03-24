// // SPDX-License-Identifier: MIT
// pragma solidity ^0.8.24;

// import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
// import {
//     AccessControlUpgradeable
// } from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
// import {
//     UUPSUpgradeable
// } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
// import {
//     Initializable
// } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";

// interface IOracle {
//     function getPrice(address asset) external view returns (uint256);
// }

// contract ChainlinkOracle is Initializable,IOracle,AccessControlUpgradeable,UUPSUpgradeable {
//     mapping(address => address) public feedMap; // asset => aggregator

//       /*============角色=============*/
//     bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");


//     function initialize(
//         address _defaultAdmin
//     ) public virtual initializer {
//         _grantRole(DEFAULT_ADMIN_ROLE, _defaultAdmin);
//     }

//     function setFeed(address asset, address feed) external {
//         feedMap[asset] = feed;
//     }

//     function getPrice(address asset) external view returns (uint256) {
//         address feed = feedMap[asset];
//         require(feed != address(0), "Oracle: feed not set");
//         (, int256 price,,,) = AggregatorV3Interface(feed).latestRoundData();
//         require(price > 0, "Oracle: invalid price");
//         return uint256(price); // Chainlink price is already scaled by 1e8 for USD pairs
//     }

//     function getFeedDecimals(address asset) external view returns (uint8) {
//         address feed = feedMap[asset];
//         require(feed != address(0), "Oracle: feed not set");
//         // 直接调用 Chainlink 接口获取 decimals
//         return AggregatorV3Interface(feed).decimals();
//     }

//     function _authorizeUpgrade(
//         address newImplementation
//     ) internal virtual override onlyRole(UPGRADER_ROLE) {}
// }